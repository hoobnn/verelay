import Foundation

/// Turns Doubao's subtitle frames into cards.
///
/// The service cuts at every clause, not every sentence: "If you need it
/// sooner," and "we could send part of the order by courier." arrive as two
/// complete source/translation pairs. One card per frame pair therefore chops
/// sentences in half. Here consecutive clauses share a card until one ends
/// the sentence, the speaker pauses or changes, or the card is long enough.
///
/// Text frames carry bare increments; the end frame carries the whole clause
/// and replaces them. Times are on the source audio's clock, and a clause's
/// translation starts at the same time as the clause.
nonisolated struct DoubaoSegmenter {
    typealias Event = TranslationEvent

    /// A silence this long ends the card even mid-sentence. The service also
    /// reports silence itself, first after two seconds.
    static let pauseMS: Int32 = 2_000
    /// Past this much speech (about 12 s) the next clause starts a new card.
    static let maximumWeight = 60.0

    /// One source clause.
    private struct Clause {
        let number: Int
        let card: Int
        let startMS: Int32
        var endMS: Int32?
        var isTranslated = false
    }

    private struct Card {
        /// Source text of the clauses that have ended.
        var source = ""
        /// Translated text of the clauses that have ended.
        var translation = ""
        var isSourceClosed = false
        var isTranslationComplete = false
    }

    private let translates: Bool
    private var streamID = ""
    private var clauses: [Clause] = []
    private var cards: [Int: Card] = [:]
    private var clauseCount = 0
    private var cardCount = 0

    private var sourceText: String?
    private var translationText: String?
    /// The clause and card the current (or last) translation belongs to.
    private var translatedClause = 0
    private var translationCard = 0
    private var translationStartMS: Int32?

    init(translates: Bool) { self.translates = translates }

    mutating func reset(streamID: String) {
        self = DoubaoSegmenter(translates: translates)
        self.streamID = streamID
    }

    /// The source card still taking clauses, with none being spoken now: the
    /// caller closes it if the silence goes on.
    var isWaitingForMore: Bool { sourceText == nil && isCardOpen }

    private var isCardOpen: Bool { cards[cardCount].map { !$0.isSourceClosed } ?? false }

    // MARK: - source

    mutating func beginSource(at startMS: Int32, speakerChanged: Bool) -> [Event] {
        var events = sourceText == nil ? [] : endSource("", at: startMS)
        if isCardOpen, let last = clauses.last {
            let paused = startMS > 0 && (last.endMS.map { startMS - $0 >= Self.pauseMS } ?? false)
            let isFull = SentenceBoundary.weight(of: cards[cardCount]?.source ?? "") >= Self.maximumWeight
            if paused || speakerChanged || isFull { events += closeSource() }
        }
        if !isCardOpen {
            cardCount += 1
            cards[cardCount] = Card()
            cards = cards.filter { $0.key > cardCount - 64 }
            events.append(identified(.speechStarted, card: cardCount, audioMS: startMS))
        }
        clauseCount += 1
        clauses.append(Clause(number: clauseCount, card: cardCount, startMS: startMS))
        if clauses.count > 64 { clauses.removeFirst(clauses.count - 64) }
        sourceText = ""
        return events
    }

    mutating func appendSource(_ text: String, at startMS: Int32) -> [Event] {
        var events = sourceText == nil ? beginSource(at: startMS, speakerChanged: false) : []
        guard !text.isEmpty else { return events }
        let clause = (sourceText ?? "") + text
        sourceText = clause
        events.append(identified(.transcript(joined(cards[cardCount]?.source, clause)), card: cardCount))
        return events
    }

    mutating func endSource(_ text: String, at endMS: Int32) -> [Event] {
        var events = sourceText == nil ? beginSource(at: 0, speakerChanged: false) : []
        let clause = text.isEmpty ? (sourceText ?? "") : text
        sourceText = nil
        if let last = clauses.indices.last, endMS > 0, endMS >= clauses[last].startMS {
            clauses[last].endMS = endMS
        }
        let source = SentenceBoundary.join(cards[cardCount]?.source ?? "", clause)
        cards[cardCount]?.source = source
        if SentenceBoundary.endsSentence(source) {
            events += closeSource()
        } else {
            events.append(identified(.transcript(trimmed(source)), card: cardCount))
        }
        return events
    }

    /// Ends the open card's source side; nothing more is added to it.
    mutating func closeSource() -> [Event] {
        guard isCardOpen, sourceText == nil, let card = cards[cardCount] else { return [] }
        cards[cardCount]?.isSourceClosed = true
        let endMS = clauses.last?.endMS
        return [
            identified(.speechStopped, card: cardCount, audioMS: endMS ?? 0),
            identified(.transcriptComplete(trimmed(card.source)), card: cardCount),
        ] + settle(cardCount)
    }

    // MARK: - translation

    mutating func beginTranslation(at startMS: Int32) -> [Event] {
        guard translates else { return [] }
        let events = translationText == nil ? [] : endTranslation("", at: 0)
        // A timed result can have covered several clauses, even though only
        // the first carried its text. An untimed result must skip all of them.
        var target = clauses.first { !$0.isTranslated && $0.number > translatedClause }
        translationStartMS = nil
        if startMS > 0, let last = clauses.last(where: { $0.startMS > 0 }),
           startMS - last.startMS <= 5_000 {
            // Prefer the clause actually speaking at this time. A tolerance
            // for early timestamps must not skip a short, exact match. A
            // missing timestamp on an older clause says nothing about later ones.
            var timed = clauses.last { $0.startMS > 0 && $0.startMS <= startMS }
            if timed == nil || timed?.endMS.map({ $0 <= startMS }) == true,
               let next = clauses.first(where: { $0.startMS > startMS }),
               next.startMS - startMS <= 300 {
                timed = next
            }
            if let timed, timed.number >= translatedClause {
                target = timed
                translationStartMS = startMS
            }
        }
        if let target, target.number >= translatedClause {
            translatedClause = target.number
            translationCard = target.card
        } else {
            // Translated in more parts than there are clauses.
            translationCard = max(translationCard, 1)
        }
        translationText = ""
        return events
    }

    mutating func appendTranslation(_ text: String, at startMS: Int32) -> [Event] {
        guard translates else { return [] }
        var events = translationText == nil ? beginTranslation(at: startMS) : []
        guard !text.isEmpty else { return events }
        let clause = (translationText ?? "") + text
        translationText = clause
        events.append(translationEvent(joined(cards[translationCard]?.translation, clause)))
        return events
    }

    mutating func endTranslation(_ text: String, at endMS: Int32) -> [Event] {
        guard translates else { return [] }
        var events = translationText == nil ? beginTranslation(at: 0) : []
        let clause = text.isEmpty ? (translationText ?? "") : text
        translationText = nil
        let settled = SentenceBoundary.join(cards[translationCard]?.translation ?? "", clause)
        cards[translationCard, default: Card()].translation = settled
        let wasComplete = cards[translationCard]?.isTranslationComplete ?? false

        // One translation may cover several clauses: those skipped over, and
        // later ones that lie entirely within its time span.
        var touched: Set<Int> = [translationCard]
        for index in clauses.indices where !clauses[index].isTranslated {
            let clause = clauses[index]
            var isCovered = clause.number <= translatedClause
            if let startMS = translationStartMS, endMS > startMS, clause.startMS >= startMS,
               clause.startMS < endMS, clause.endMS.map({ $0 <= endMS }) ?? true,
               !(sourceText != nil && index == clauses.indices.last) {
                isCovered = true
            }
            guard isCovered else { continue }
            clauses[index].isTranslated = true
            touched.insert(clause.card)
        }
        for card in touched.sorted() { events += settle(card) }
        // Otherwise just completed above, with this same text.
        if wasComplete || cards[translationCard]?.isTranslationComplete == false {
            events.append(translationEvent(trimmed(settled)))
        }
        return events
    }

    /// The service is done: whatever is open will get nothing more.
    mutating func finish() -> [Event] {
        var events = sourceText == nil ? [] : endSource("", at: 0)
        events += closeSource()
        if translationText != nil { events += endTranslation("", at: 0) }
        for index in clauses.indices { clauses[index].isTranslated = true }
        for card in cards.keys.sorted() { events += settle(card) }
        return events
    }

    // MARK: - events

    /// Completes a card once its source is closed and all of it translated.
    private mutating func settle(_ number: Int) -> [Event] {
        guard translates, let card = cards[number], card.isSourceClosed, !card.isTranslationComplete,
              !clauses.contains(where: { $0.card == number && !$0.isTranslated }) else { return [] }
        cards[number]?.isTranslationComplete = true
        return [identified(card.translation.isEmpty
            ? .responseFinished("completed") : .translationComplete(trimmed(card.translation)),
            card: number)]
    }

    /// A completed card only accepts a further completion, so a late second
    /// part of its translation is sent as one.
    private func translationEvent(_ text: String) -> Event {
        let isComplete = cards[translationCard]?.isTranslationComplete ?? false
        return identified(isComplete ? .translationComplete(text) : .translation(text), card: translationCard)
    }

    private func joined(_ settled: String?, _ clause: String) -> String {
        trimmed(SentenceBoundary.join(settled ?? "", clause))
    }

    private func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func identified(_ event: Event, card: Int, audioMS: Int32? = nil) -> Event {
        .identified(.init(streamID: streamID, itemID: "seg-\(card)", audioMS: audioMS.map(Int.init)), event)
    }
}
