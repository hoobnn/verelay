import Foundation

// MARK: - Output Audio Gate (24 kHz PCM sample-count driven)

/// Filters the continuous 24 kHz silence frames some services send so `TranslationPlayer`
/// does not falsely duck original audio during quiet spans or same-language speech.
/// Every duration is counted in PCM samples, never wall-clock time, because
/// server frames arrive in bursts.
nonisolated struct OutputAudioGate: Sendable {
    enum Action: Sendable, Equatable {
        case opened(responseID: String)
        case audio(responseID: String, Data)
        case closed(responseID: String)
    }

    struct Output: Sendable, Equatable {
        let actions: [Action]
        let hadVoiceAudio: Bool
    }

    /// 25 ms sub-frame at 24 kHz mono Int16 (divides 250 ms / 12,000 B Gemini chunks evenly).
    static let windowBytes = 1_200
    /// 250 ms preroll doubles as a jitter buffer against mid-sentence stalls.
    static let prerollBytes = 12_000
    /// 500 ms tail hangover preserves soft syllable endings.
    static let hangoverBytes = 24_000
    /// Above observed near-silence noise floor (peak ≈ 62 / -54 dBFS).
    static let threshold: Int16 = 128

    private(set) var isActive = false
    private(set) var currentResponseID: String?
    private var responseSequence = 0
    private var quietBytes = 0
    private var preroll: [Data] = []
    private var prerollTotalBytes = 0
    private var remainder = Data()
    private var sawNonZero = false

    mutating func process(_ chunk: Data) -> Output {
        guard !chunk.isEmpty else { return Output(actions: [], hadVoiceAudio: false) }
        // Discard tiny leading zero-byte PCM chunks per Live API guidance.
        if !sawNonZero {
            if chunk.count <= 4, chunk.allSatisfy({ $0 == 0 }) {
                return Output(actions: [], hadVoiceAudio: false)
            }
            if SilenceGate.peak(of: chunk) > 0 { sawNonZero = true }
        }

        remainder.append(chunk)
        var actions: [Action] = []
        var activeBatch = Data()
        var hadVoiceAudio = false

        func flushBatch() {
            guard !activeBatch.isEmpty, let id = currentResponseID else { return }
            actions.append(.audio(responseID: id, activeBatch))
            activeBatch = Data()
        }

        while remainder.count >= Self.windowBytes {
            let sub = Data(remainder.prefix(Self.windowBytes))
            remainder.removeFirst(Self.windowBytes)

            if SilenceGate.peak(of: sub) > Int(Self.threshold) {
                hadVoiceAudio = true
                quietBytes = 0
                if !isActive {
                    isActive = true
                    responseSequence += 1
                    let id = "resp-\(responseSequence)"
                    currentResponseID = id
                    actions.append(.opened(responseID: id))
                    for pre in preroll { activeBatch.append(pre) }
                    preroll.removeAll(keepingCapacity: true)
                    prerollTotalBytes = 0
                }
                activeBatch.append(sub)
            } else if isActive {
                activeBatch.append(sub)
                quietBytes += sub.count
                if quietBytes >= Self.hangoverBytes {
                    flushBatch()
                    if let id = currentResponseID {
                        actions.append(.closed(responseID: id))
                    }
                    isActive = false
                    currentResponseID = nil
                    quietBytes = 0
                }
            } else {
                preroll.append(sub)
                prerollTotalBytes += sub.count
                while prerollTotalBytes > Self.prerollBytes, !preroll.isEmpty {
                    prerollTotalBytes -= preroll.removeFirst().count
                }
            }
        }
        flushBatch()
        return Output(actions: actions, hadVoiceAudio: hadVoiceAudio)
    }

    mutating func closeIfActive() -> [Action] {
        var actions: [Action] = []
        if isActive, let id = currentResponseID {
            if !remainder.isEmpty {
                actions.append(.audio(responseID: id, remainder))
            }
            actions.append(.closed(responseID: id))
        }
        isActive = false
        currentResponseID = nil
        quietBytes = 0
        preroll.removeAll(keepingCapacity: true)
        prerollTotalBytes = 0
        remainder.removeAll(keepingCapacity: true)
        sawNonZero = false
        return actions
    }
}

// MARK: - Virtual Segment Tracker (sample-clock driven)

/// Cuts the two running transcripts of Gemini and OpenAI into `Verelay` cards (`seg-n`).
///
/// The service sends source and translation as separate running texts, about
/// once a second, with no turns and no link between them. The translation
/// lags the source, and a sentence usually ends in the middle of a chunk. So
/// a card closes when a translated sentence ends, takes the source sentences
/// that match it, and hands whatever has been said since to the next card.
/// The match goes by how much is said on either side, because one sentence
/// may be translated as two or two as one.
///
/// Text events carry the card's full text, since a cut moves text on to the
/// next card.
nonisolated struct StreamSegmentTracker: Sendable {
    /// 2.5 s of 24 kHz quiet samples closes a finished utterance without
    /// falsely splitting across a single missed 1 s transcription tick.
    static let quietCloseSamples = 24_000 * 5 / 2
    /// How far apart in weight the two sides of a card normally are, and may
    /// be at most.
    private static let fairImbalance = 1.5
    private static let maximumImbalance = 2.0
    /// A side this heavy (about 15 s of speech) is cut without waiting for
    /// its counterpart; text with no sentence end at all gets twice as long.
    private static let softLimit = 70.0

    private let sourceLanguage: String
    private let targetLanguage: String?
    private var streamID: String

    private var segmentIndex = 0
    private(set) var isOpen = false
    /// Text arrived less than `quietCloseSamples` ago. Outlasts the card: a
    /// closed sentence does not mean the service has nothing more on its way.
    private(set) var isActive = false
    private var sourceText = ""
    private var translationText = ""
    private var quietSamples = 0

    init(sourceLanguage: String, targetLanguage: String?, streamID: String = "gemini") {
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.streamID = streamID
    }

    mutating func resetStream(_ newStreamID: String) {
        self = StreamSegmentTracker(
            sourceLanguage: sourceLanguage, targetLanguage: targetLanguage, streamID: newStreamID
        )
    }

    mutating func accept(
        inputText: String?,
        outputText: String?,
        hadVoiceAudio: Bool,
        sampleCount: Int
    ) -> [TranslationClient.Event] {
        let input = GeminiLiveProtocol.normalizeSourceText(inputText ?? "", sourceLanguage: sourceLanguage)
        let output = targetLanguage != nil ? (outputText ?? "") : ""

        guard !input.isEmpty || !output.isEmpty else {
            guard isActive else { return [] }
            quietSamples = hadVoiceAudio ? 0 : quietSamples + max(sampleCount, 0)
            return quietSamples >= Self.quietCloseSamples ? closeOpen(status: "completed") : []
        }

        quietSamples = 0
        isActive = true
        sourceText += input
        translationText += output
        var events = openIfNeeded()
        var changedSource = !input.isEmpty, changedTranslation = !output.isEmpty
        while let cut = nextCut() {
            let source = String(sourceText[cut.source...])
            let translation = String(translationText[cut.translation...])
            sourceText = String(sourceText[..<cut.source])
            translationText = String(translationText[..<cut.translation])
            events += closeCard(status: "completed")
            // Leading space only: the next chunk may rely on the trailing one.
            sourceText = String(source.drop(while: \.isWhitespace))
            translationText = String(translation.drop(while: \.isWhitespace))
            events += openIfNeeded()
            changedSource = true
            changedTranslation = true
        }
        if changedSource, !sourceText.isEmpty {
            events.append(identified(.transcript(Self.trimmed(sourceText))))
        }
        if changedTranslation, !translationText.isEmpty {
            events.append(identified(.translation(Self.trimmed(translationText))))
        }
        return events
    }

    /// Ends the stream's current utterance: nothing more is expected.
    mutating func closeOpen(status: String) -> [TranslationClient.Event] {
        quietSamples = 0
        isActive = false
        return closeCard(status: status)
    }

    private mutating func openIfNeeded() -> [TranslationClient.Event] {
        guard !isOpen, !Self.trimmed(sourceText + translationText).isEmpty else { return [] }
        segmentIndex += 1
        isOpen = true
        return [identified(.speechStarted)]
    }

    private mutating func closeCard(status: String) -> [TranslationClient.Event] {
        guard isOpen else { return [] }
        isOpen = false
        var events: [TranslationClient.Event] = [
            identified(.speechStopped),
            identified(.transcriptComplete(Self.trimmed(sourceText))),
        ]
        if targetLanguage != nil {
            events.append(identified(.translationComplete(Self.trimmed(translationText))))
        }
        events.append(identified(.responseFinished(status)))
        sourceText = ""
        translationText = ""
        return events
    }

    // MARK: - cutting

    private typealias Cut = (source: String.Index, translation: String.Index)

    /// Where the open card should end, or nil to keep it open.
    private func nextCut() -> Cut? {
        let sourceEnds = SentenceBoundary.ends(in: sourceText)
        guard targetLanguage != nil else {
            let end = sourceEnds.first ?? Self.forcedEnd(in: sourceText)
            return end.map { ($0, translationText.startIndex) }
        }
        guard !translationText.isEmpty else {
            // Speech already in the target language is not translated. Until
            // that much has gone by, the translation may just be late.
            guard SentenceBoundary.weight(of: sourceText) >= Self.softLimit,
                  let end = sourceEnds.last ?? Self.forcedEnd(in: sourceText) else { return nil }
            return (end, translationText.startIndex)
        }

        for translationEnd in SentenceBoundary.ends(in: translationText) {
            let said = SentenceBoundary.weight(of: translationText[..<translationEnd])
            let candidates = sourceEnds.map { end in
                (end: end, imbalance: Self.imbalance(SentenceBoundary.weight(of: sourceText[..<end]), said))
            }
            // The first fair match, not the best: a short sentence after it
            // often evens out the count without belonging here.
            let match = candidates.first { $0.imbalance <= Self.fairImbalance }
                ?? candidates.min { $0.imbalance < $1.imbalance }
            if let match, match.imbalance <= Self.maximumImbalance { return (match.end, translationEnd) }
            // No fair match, and neither side is likely to produce one.
            if said >= Self.softLimit { return (match?.end ?? sourceText.endIndex, translationEnd) }
        }
        guard let end = Self.forcedEnd(in: translationText) else { return nil }
        return (sourceEnds.last ?? sourceText.endIndex, end)
    }

    /// How many times heavier one side is; the constant keeps two-word
    /// sentences from looking lopsided.
    private static func imbalance(_ first: Double, _ second: Double) -> Double {
        let ratio = (first + 2) / (second + 2)
        return max(ratio, 1 / ratio)
    }

    /// For text that never ends a sentence: its last word boundary, once it
    /// is twice the soft limit.
    private static func forcedEnd(in text: String) -> String.Index? {
        guard SentenceBoundary.weight(of: text) >= softLimit * 2 else { return nil }
        guard let space = text.dropLast().lastIndex(where: { $0.isWhitespace || "，、；,;".contains($0) })
        else { return text.endIndex }
        return text.index(after: space)
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func identified(_ event: TranslationClient.Event) -> TranslationClient.Event {
        .identified(.init(streamID: streamID, itemID: "seg-\(segmentIndex)"), event)
    }
}
