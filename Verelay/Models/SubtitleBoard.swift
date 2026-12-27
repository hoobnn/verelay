import Foundation
import Observation

/// The turns on the board, and the state machine that fills them.
///
/// Knows nothing of sockets, devices or preferences: translation events go in,
/// turns come out. Kept apart from `SubtitleModel`, which runs the session.
@MainActor
@Observable
final class SubtitleBoard {
    typealias Direction = SubtitleModel.Direction
    typealias Entry = SubtitleModel.Entry
    typealias Speaker = SubtitleModel.Speaker
    typealias VisibleEntry = SubtitleModel.VisibleEntry

    private(set) var entries: [Entry] = []
    @ObservationIgnored private var archivedEntries: [ArchivedEntry] = []
    @ObservationIgnored private var liveEntries: [Direction: Entry] = [:]
    @ObservationIgnored private var serverEntries: [String: Entry] = [:]
    @ObservationIgnored private var serverAliases: [String: String] = [:]
    @ObservationIgnored private var serverResponses: [String: Set<String>] = [:]
    @ObservationIgnored private var serverResponseStatus: [String: String] = [:]
    @ObservationIgnored private var retiredServerItems = Set<String>()
    @ObservationIgnored private var retiredServerOrder: [String] = []

    /// The mode the turns were produced under. See `SubtitleModel.runningMode`.
    var mode: SubtitleModel.SessionMode

    /// Called for every change to the text, so it must be cheap.
    @ObservationIgnored var onChange: (() -> Void)?
    /// A failure that concerns one turn rather than the session.
    @ObservationIgnored var onNotice: ((String) -> Void)?

    private static let residentEntryLimit = 500
    private static let renderedEntryLimit = 250

    private struct ArchivedEntry {
        let direction: Direction
        let transcript: String
        let translation: String
        let startedAt: Date
        let isAgent: Bool
    }

    init(mode: SubtitleModel.SessionMode) { self.mode = mode }

    /// Read several times per redraw of the board's header, so it counts in
    /// place rather than building a filtered copy of the board to measure.
    var entryCount: Int { archivedEntries.count + entries.count { $0.isVisible } }
    /// The turns the board draws: the most recent window of them, minus any
    /// that has no text yet, each paired with how it groups against the turn
    /// drawn above it.
    ///
    /// An entry is opened by the first event of an utterance and filled as
    /// recognition returns, so between those two moments it holds two empty
    /// strings — and a turn that recognises to nothing holds them until it is
    /// sealed. `seal` drops the ones that stayed empty, so the blanks that
    /// reach here are the open ones, one per direction at most. They are not
    /// visible as text, but the row still drew its rail and claimed its
    /// spacing, so on a two-sided call the board grew a bare coloured tick
    /// ahead of each side's next sentence.
    ///
    /// The grouping is recomputed here rather than read off the entry's own
    /// `continuesRun`, because that flag is set against the entry's raw
    /// neighbour — and once the blanks are dropped, the raw neighbour is not
    /// the row the reader sees above it. An open blank between two of our
    /// turns would otherwise split them into two runs and repeat the speaker
    /// label with nothing in between to justify it.
    var visibleEntries: [VisibleEntry] {
        var rows: [VisibleEntry] = []
        var previous: Speaker?
        for entry in entries.suffix(Self.renderedEntryLimit) where !entry.isEmpty {
            rows.append(VisibleEntry(
                entry: entry,
                continuesRun: previous == entry.speaker,
                startsNewSpeaker: previous != nil && previous != entry.speaker
            ))
            previous = entry.speaker
        }
        return rows
    }

    /// Every turn the board holds, archived ones included, minus the blanks.
    var turns: [SessionRecord.Turn] {
        archivedEntries.map {
            SessionRecord.Turn(direction: $0.direction, startedAt: $0.startedAt,
                               transcript: $0.transcript, translation: $0.translation,
                               isAgent: $0.isAgent)
        } + entries.filter { !$0.isEmpty }.map {
            SessionRecord.Turn(direction: $0.direction, startedAt: $0.startedAt,
                               transcript: $0.transcript, translation: $0.translation,
                               isAgent: $0.isAgent)
        }
    }

    func clear() {
        serverEntries.removeAll()
        serverAliases.removeAll()
        serverResponses.removeAll()
        serverResponseStatus.removeAll()
        retiredServerItems.removeAll()
        retiredServerOrder.removeAll()
        entries.removeAll()
        archivedEntries.removeAll()
        liveEntries.removeAll()
    }

    // MARK: - events

    /// Applies one event's text. Events that carry none are ignored.
    func apply(_ event: TranslationEvent, from direction: Direction) {
        switch event {
        case .identified(let identity, let payload):
            handleServerEvent(payload, identity: identity, direction: direction)
        case .streamStarted:
            finishServerEntries(direction, status: "interrupted")
        case .transcript(let text):
            liveEntry(direction).transcript = text
            noteLiveTextChanged()
        case .transcriptDelta(let text):
            liveEntry(direction).transcript += text
            noteLiveTextChanged()
        case .transcriptComplete(let text):
            if !text.isEmpty { liveEntry(direction).transcript = text }
            noteLiveTextChanged()
            // Transcribing, this is the last event an utterance gets: no
            // translation follows, so nothing else would ever close the entry
            // and every later delta would append onto the same card. While
            // translating the seal is left to `translationComplete`, which
            // arrives after this one — sealing here would strand the
            // translation in a fresh entry of its own.
            if mode == .transcribe { seal(direction) }
        case .translation(let text):
            liveEntry(direction).translation = text
            noteLiveTextChanged()
        case .translationDelta(let text):
            liveEntry(direction).translation += text
            noteLiveTextChanged()
        case .translationComplete(let text):
            if !text.isEmpty { liveEntry(direction).translation = text }
            noteLiveTextChanged()
            seal(direction)
        case .finished:
            finishServerEntries(direction, status: "interrupted")
            seal(direction)
        case .itemLinked, .responseFinished, .responseOpened, .sessionReady, .audio,
             .audioComplete, .audioStreamEnded, .speechStarted, .speechStopped, .failed:
            break
        }
    }

    /// Entry currently being written to, appending a fresh one
    /// when the previous utterance from *this direction* has been sealed.
    ///
    /// The two directions interleave on one timeline, so the open entry for one
    /// side is not necessarily the last one on the board — the far end can start
    /// a sentence while ours is still streaming. Keeping a direct reference
    /// makes lookup O(1) and lets SwiftUI invalidate only this card.
    private func liveEntry(_ direction: Direction) -> Entry {
        if let entry = liveEntries[direction], !entry.isComplete { return entry }
        let entry = Entry(direction: direction)
        // The run flags are fixed the moment the card joins the board: what
        // sits above it never changes afterwards, because entries are only
        // ever appended here and removed by `seal` — which repairs them.
        if let previous = entries.last {
            entry.continuesRun = previous.speaker == entry.speaker
            entry.startsNewSpeaker = previous.speaker != entry.speaker
        }
        entries.append(entry)
        liveEntries[direction] = entry
        trimResidentEntries()
        return entry
    }

    /// Bumped whenever the live card's text grows, so the view can follow the
    /// bottom of the board without watching the text itself.
    ///
    /// Coalesced to one bump per run loop turn: the service sends deltas
    /// several times a second per direction, and each one that reached the
    /// view as a distinct change forced a scroll and a layout pass over the
    /// whole list. Batching them costs nothing visible — the scroll position
    /// can only change once per frame anyway — and takes the list's redraw
    /// cost off the critical path of an arriving word.
    private(set) var scrollTick = 0
    @ObservationIgnored private var isScrollTickScheduled = false

    private func noteLiveTextChanged() {
        onChange?()
        guard !isScrollTickScheduled else { return }
        isScrollTickScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isScrollTickScheduled = false
            self.scrollTick &+= 1
        }
    }

    /// Marks that direction's current utterance done so the next event from it
    /// starts a new one.
    func seal(_ direction: Direction) {
        guard let entry = liveEntries.removeValue(forKey: direction),
              let index = entries.firstIndex(where: { $0 === entry }) else { return }
        if entry.isEmpty {
            entries.remove(at: index)
            // The card that followed the removed one now has a different
            // neighbour above it, so its run flags describe a board that no
            // longer exists. Only that one card can be affected: everything
            // further down still has the same predecessor it always had.
            repairRunFlags(at: index)
            return
        }
        entry.isComplete = true
        trimResidentEntries()
    }

    /// Keeps observation and layout metadata bounded on multi-hour calls.
    /// Only completed prefix entries are archived, so a still-streaming turn
    /// is never detached from the card the user is watching.
    private func trimResidentEntries() {
        guard entries.count > Self.residentEntryLimit else { return }
        let batchSize = min(100, entries.count - Self.residentEntryLimit + 99)
        let completedPrefix = entries.prefix(batchSize).prefix { $0.isComplete }
        guard !completedPrefix.isEmpty else { return }
        archivedEntries.append(contentsOf: completedPrefix.map {
            ArchivedEntry(
                direction: $0.direction,
                transcript: $0.transcript,
                translation: $0.translation,
                startedAt: $0.startedAt,
                isAgent: $0.isAgent
            )
        })
        entries.removeFirst(completedPrefix.count)
        pruneServerEntries()
        repairRunFlags(at: 0)
    }

    /// Recomputes one entry's run flags against whatever now precedes it.
    private func repairRunFlags(at index: Int) {
        guard entries.indices.contains(index) else { return }
        let entry = entries[index]
        let previous = index > 0 ? entries[index - 1].speaker : nil
        let continues = previous == entry.speaker
        let startsNew = previous != nil && previous != entry.speaker
        // Guarded: a linked item repairs the whole board, and an unguarded
        // write is an observation event per turn even when nothing moved.
        if entry.continuesRun != continues { entry.continuesRun = continues }
        if entry.startsNewSpeaker != startsNew { entry.startsNewSpeaker = startsNew }
    }

    // MARK: - server items

    /// The source item owns the card. Output items are aliases established only
    /// by a type-verified previous_item_id link, never by arrival order.
    private func handleServerEvent(_ event: TranslationEvent,
        identity: TranslationEvent.Identity, direction: Direction) {
        let prefix = direction.rawValue + "/" + identity.streamID
        func itemKey(_ id: String) -> String { prefix + "/item/" + id }
        let responseKey = identity.responseID.map { prefix + "/response/" + $0 }

        if case .itemLinked(let output, let source) = event {
            let outputKey = itemKey(output), sourceKey = itemKey(source)
            guard !retiredServerItems.contains(sourceKey), !retiredServerItems.contains(outputKey) else { return }
            let old = serverEntries[outputKey]
            let target = serverEntry(sourceKey, direction: direction)
            if let old, old !== target {
                if !old.translation.isEmpty { target.translation = old.translation }
                target.translationComplete = target.translationComplete || old.translationComplete
                if let status = old.responseStatus { target.responseStatus = status }
                serverEntries.removeValue(forKey: outputKey)
                entries.removeAll { $0 === old }
                for index in entries.indices { repairRunFlags(at: index) }
            }
            serverAliases[outputKey] = sourceKey
            updateServerCompletion(target)
            noteLiveTextChanged()
            return
        }

        if case .responseFinished(let status) = event, identity.itemID == nil {
            guard let responseKey else { return }
            serverResponseStatus[responseKey] = status
            for key in serverResponses[responseKey] ?? [] {
                guard let entry = serverEntries[serverAliases[key] ?? key] else { continue }
                entry.responseStatus = status
                updateServerCompletion(entry)
            }
            // Bound orphan responses from incomplete/malformed streams.
            if serverResponseStatus.count > 2048 {
                serverResponseStatus = serverResponseStatus.filter { serverResponses[$0.key] != nil }
            }
            trimResidentEntries()
            return
        }

        guard let itemID = identity.itemID else { return }
        let rawKey = itemKey(itemID)
        let key = serverAliases[rawKey] ?? rawKey
        guard !retiredServerItems.contains(key), !retiredServerItems.contains(rawKey) else { return }
        // Audio is routed before main-actor batching; it must not create cards.
        if case .audio = event { return }
        if case .audioComplete = event { return }
        let entry = serverEntry(key, direction: direction)
        if let responseKey {
            serverResponses[responseKey, default: []].insert(rawKey)
            if let status = serverResponseStatus[responseKey] { entry.responseStatus = status }
        }
        switch event {
        case .speechStarted: entry.speechStartMS = identity.audioMS
        case .speechStopped: entry.speechEndMS = identity.audioMS
        case .transcript(let text):
            if !entry.sourceComplete { entry.transcript = text }
        case .transcriptDelta(let text):
            if !entry.sourceComplete { entry.transcript += text }
        case .transcriptComplete(let text):
            if !text.isEmpty { entry.transcript = text }
            entry.sourceComplete = true
        case .translation(let text):
            if !entry.translationComplete { entry.translation = text }
        case .translationDelta(let text):
            if !entry.translationComplete { entry.translation += text }
        case .translationComplete(let text):
            if !text.isEmpty { entry.translation = text }
            entry.translationComplete = true
        case .responseFinished(let status): entry.responseStatus = status
        case .failed(let message):
            entry.sourceComplete = true
            entry.responseStatus = "failed"
            onNotice?(message)
        default: break
        }
        updateServerCompletion(entry)
        noteLiveTextChanged()
        trimResidentEntries()
    }

    private func serverEntry(_ key: String, direction: Direction) -> Entry {
        if let entry = serverEntries[key] { return entry }
        let entry = Entry(direction: direction)
        entries.append(entry)
        repairRunFlags(at: entries.count - 1)
        serverEntries[key] = entry
        return entry
    }

    private func updateServerCompletion(_ entry: Entry) {
        entry.isComplete = entry.sourceComplete && (mode == .transcribe
            || entry.translationComplete || entry.responseStatus != nil)
    }

    /// Closes what a stream that ended left open.
    func finishServerEntries(_ direction: Direction, status: String) {
        for entry in serverEntries.values where entry.direction == direction && !entry.isComplete {
            entry.isComplete = true
            // Missing ASR completion/link is not evidence of a cancelled
            // translation. Only flag actual unfinished translation content.
            if entry.responseStatus == nil, !entry.translationComplete, !entry.translation.isEmpty {
                entry.responseStatus = status
            }
        }
    }

    private func pruneServerEntries() {
        let retained = Set(entries.map(\.id))
        let expired = serverEntries.filter { !retained.contains($0.value.id) }.map(\.key)
        for key in expired {
            serverEntries.removeValue(forKey: key)
            if retiredServerItems.insert(key).inserted { retiredServerOrder.append(key) }
        }
        for (alias, key) in serverAliases where retiredServerItems.contains(key) {
            serverAliases.removeValue(forKey: alias)
            if retiredServerItems.insert(alias).inserted { retiredServerOrder.append(alias) }
        }
        while retiredServerOrder.count > 4096 { retiredServerItems.remove(retiredServerOrder.removeFirst()) }
        serverResponses = serverResponses.mapValues { keys in
            keys.filter { !retiredServerItems.contains($0) }
        }.filter { !$0.value.isEmpty }
        serverResponseStatus = serverResponseStatus.filter { serverResponses[$0.key] != nil }
    }

    // MARK: - agent turns

    /// The agent's turn on the board, on our side: what the far end heard
    /// as the translation, and its gloss in our language under it.
    func appendAgentTurn(_ turn: CallAgent.Turn) {
        let entry = Entry(direction: .local, transcript: turn.gloss,
                          translation: turn.say, isComplete: true)
        entry.isAgent = true
        entry.sourceComplete = true
        entry.translationComplete = true
        entries.append(entry)
        repairRunFlags(at: entries.count - 1)
        noteLiveTextChanged()
        trimResidentEntries()
    }

    func updateAgentTurn(_ previous: CallAgent.Turn, to next: CallAgent.Turn) {
        guard let entry = entries.last(where: {
            $0.isAgent && $0.translation == previous.say && $0.transcript == previous.gloss
        }) else { return }
        entry.translation = next.say
        entry.transcript = next.gloss
        noteLiveTextChanged()
    }

    /// A turn the far end never heard — synthesis failed or was cut off
    /// before its first sound — comes off the board again.
    func withdrawAgentTurn(_ turn: CallAgent.Turn) {
        guard let index = entries.lastIndex(where: {
            $0.isAgent && $0.translation == turn.say && $0.transcript == turn.gloss
        }) else { return }
        entries.remove(at: index)
        repairRunFlags(at: index)
        noteLiveTextChanged()
    }

    #if DEBUG
    /// Fills the board in one go. See `SubtitleModel.seedSampleBoard`.
    func seed(_ sample: [Entry]) {
        clear()
        entries = sample
        if let open = entries.last(where: { !$0.isComplete }) {
            liveEntries[open.direction] = open
        }
        // Built here in one go rather than grown through `liveEntry`, so the
        // run flags it would have written are filled in after the fact.
        for index in entries.indices { repairRunFlags(at: index) }
    }
    #endif
}
