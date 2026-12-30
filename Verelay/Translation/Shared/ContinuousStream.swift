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
    /// A stream of symbols or one unbroken word can have almost zero weight.
    private static let byteLimit = 4_096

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
    /// The last card was forced shut while waiting for output. Only a
    /// translation arriving before the next source or pause can amend it.
    private var lateTranslation: String?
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
    ) -> [TranslationEvent] {
        let input = GeminiLiveProtocol.normalizeSourceText(inputText ?? "", sourceLanguage: sourceLanguage)
        let output = targetLanguage != nil ? (outputText ?? "") : ""

        // Whitespace alone separates words but is not speech: keep it without
        // restarting the quiet count or opening a card.
        guard !input.allSatisfy(\.isWhitespace) || !output.allSatisfy(\.isWhitespace) else {
            if isOpen {
                sourceText += input
                translationText += output
            } else if input.isEmpty, let previous = lateTranslation {
                lateTranslation = previous + output
            }
            guard isActive else { return [] }
            quietSamples = hadVoiceAudio ? 0 : quietSamples + max(sampleCount, 0)
            return quietSamples >= Self.quietCloseSamples ? closeOpen(status: "completed") : []
        }

        quietSamples = 0
        isActive = true
        if input.isEmpty, let previous = lateTranslation,
           previous.utf8.count + output.utf8.count <= Self.byteLimit {
            let amended = previous + output
            lateTranslation = amended
            return [identified(.translationComplete(Self.trimmed(amended)))]
        }
        lateTranslation = nil
        sourceText += input
        translationText += output
        var events: [TranslationEvent] = []
        var source = Sentences(sourceText)
        var translation = Sentences(translationText)
        var split = false
        while let cut = nextCut(source: source, translation: translation) {
            sourceText = source.take(through: cut.source)
            translationText = translation.take(through: cut.translation)
            events += openIfNeeded()
            if cut.sourceLimited, isOpen, source.remaining.isEmpty, translation.remaining.isEmpty,
               translationText.utf8.count <= Self.byteLimit {
                lateTranslation = translationText
            }
            events += closeCard(status: "completed")
            split = true
        }
        if split {
            sourceText = String(source.remaining)
            translationText = String(translation.remaining)
        }
        events += openIfNeeded()
        let changedSource = split || !input.isEmpty
        let changedTranslation = split || !output.isEmpty
        if changedSource, !sourceText.isEmpty {
            events.append(identified(.transcript(Self.trimmed(sourceText))))
        }
        if changedTranslation, !translationText.isEmpty {
            events.append(identified(.translation(Self.trimmed(translationText))))
        }
        return events
    }

    /// Ends the stream's current utterance: nothing more is expected.
    mutating func closeOpen(status: String) -> [TranslationEvent] {
        quietSamples = 0
        isActive = false
        lateTranslation = nil
        return closeCard(status: status)
    }

    private mutating func openIfNeeded() -> [TranslationEvent] {
        guard !isOpen, !Self.trimmed(sourceText + translationText).isEmpty else { return [] }
        segmentIndex += 1
        isOpen = true
        return [identified(.speechStarted)]
    }

    private mutating func closeCard(status: String) -> [TranslationEvent] {
        guard isOpen else { return [] }
        isOpen = false
        var events: [TranslationEvent] = [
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

    /// A single update can contain many complete pairs. Keep indices and
    /// cumulative speech weights in the original strings so that taking a
    /// card never copies or rescans the remaining sentences.
    private struct Sentences {
        typealias End = (index: String.Index, weight: Double)
        private(set) var remaining: Substring
        private(set) var ends: ArraySlice<End>
        private(set) var consumed = 0.0
        private let total: Double

        init(_ text: String) {
            var previous = text.startIndex
            var weight = 0.0
            let boundaries: [End] = SentenceBoundary.ends(in: text).map { index in
                weight += SentenceBoundary.weight(of: text[previous..<index])
                previous = index
                return (index, weight)
            }
            ends = boundaries[...]
            remaining = text[...]
            total = weight + SentenceBoundary.weight(of: text[previous...])
        }

        mutating func take(through proposed: String.Index) -> String {
            let index = limitedEnd(through: proposed)
            let piece = String(remaining[..<index])
            var previous = remaining.startIndex
            while let first = ends.first, first.index <= index {
                consumed = first.weight
                previous = first.index
                ends.removeFirst()
            }
            if previous < index {
                consumed += SentenceBoundary.weight(of: remaining[previous..<index])
            }
            // Keep trailing whitespace, as the next update can rely on it.
            remaining = remaining[index...].drop(while: \.isWhitespace)
            return piece
        }

        /// A whole backlog can arrive in a single update. Bound both sides
        /// even for a matched pair, without breaking a composed character.
        private func limitedEnd(through proposed: String.Index) -> String.Index {
            let piece = remaining[..<proposed]
            guard piece.utf8.count > byteLimit else { return proposed }
            let limit = piece.utf8.index(piece.startIndex, offsetBy: byteLimit)
            var end = piece.startIndex
            var separator: String.Index?
            while end < limit {
                let next = piece.index(after: end)
                guard next <= limit else { break }
                if Self.isSeparator(piece[end]) { separator = next }
                end = next
            }
            // A single grapheme may itself exceed the limit. Always advance.
            return separator ?? (end > piece.startIndex ? end : piece.index(after: end))
        }

        private static func isSeparator(_ character: Character) -> Bool {
            character.isWhitespace || "，、；,;".contains(character)
        }

        /// Cut the source even when a translation is missing or has stalled.
        var sourceLimit: String.Index? {
            if let last = ends.last, remaining.utf8.count >= byteLimit || total - consumed >= softLimit {
                let boundary = ends.first {
                    $0.weight - consumed >= softLimit || remaining[..<$0.index].utf8.count >= byteLimit
                }
                return boundary?.index ?? last.index
            }
            return forcedEnd
        }

        /// With no sentence end, allow twice as much speech and prefer the
        /// last word boundary. The byte cap also covers single words or symbols.
        var forcedEnd: String.Index? {
            guard remaining.utf8.count >= byteLimit || total - consumed >= softLimit * 2 else { return nil }
            guard remaining.utf8.count <= byteLimit,
                  let space = remaining.dropLast().lastIndex(where: Self.isSeparator)
            else { return remaining.endIndex }
            return remaining.index(after: space)
        }
    }

    /// Where the open card should end, or nil to keep it open.
    private func nextCut(
        source: Sentences, translation: Sentences
    ) -> (source: String.Index, translation: String.Index, sourceLimited: Bool)? {
        guard targetLanguage != nil else {
            let end = source.ends.first?.index ?? source.forcedEnd
            return end.map { ($0, translation.remaining.startIndex, false) }
        }
        guard !translation.remaining.isEmpty else {
            return source.sourceLimit.map { ($0, translation.remaining.startIndex, true) }
        }

        for translated in translation.ends {
            let said = translated.weight - translation.consumed
            // The first fair match, not the best: a short sentence after it
            // often evens out the count without belonging here.
            var bestEnd: String.Index?
            var best = Double.infinity
            for spoken in source.ends {
                let weight = spoken.weight - source.consumed
                let imbalance = Self.imbalance(weight, said)
                if imbalance <= Self.fairImbalance { return (spoken.index, translated.index, false) }
                if imbalance < best { best = imbalance; bestEnd = spoken.index }
                if weight >= said { break }
            }
            if let bestEnd, best <= Self.maximumImbalance { return (bestEnd, translated.index, false) }
            if said >= Self.softLimit { return (bestEnd ?? source.remaining.endIndex, translated.index, false) }
        }
        if let end = translation.forcedEnd {
            return (source.ends.last?.index ?? source.remaining.endIndex, end, false)
        }
        return source.sourceLimit.map { ($0, translation.remaining.endIndex, true) }
    }

    /// How many times heavier one side is; the constant keeps two-word
    /// sentences from looking lopsided.
    private static func imbalance(_ first: Double, _ second: Double) -> Double {
        let ratio = (first + 2) / (second + 2)
        return max(ratio, 1 / ratio)
    }

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func identified(_ event: TranslationEvent) -> TranslationEvent {
        .identified(.init(streamID: streamID, itemID: "seg-\(segmentIndex)"), event)
    }
}
