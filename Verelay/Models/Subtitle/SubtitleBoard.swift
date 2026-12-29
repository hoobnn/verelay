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
    // Keep the order of old, still-open turns without pinning every newer
    // completed entry in the observable list.
    @ObservationIgnored private var archive: [SessionRecord.Turn?] = []
    @ObservationIgnored private var openSlots: [UUID: Int] = [:]
    // Agent text may already be complete while playback is still pending.
    // Keep it editable until its receipt, even after a long wait on the lane.
    @ObservationIgnored private var pendingAgentTurns = Set<UUID>()
    // A silent server turn can still receive a late translation. Keep its
    // position for a short window without allocating a row or an archive slot.
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var rowOrder: [UUID: Int] = [:]
    @ObservationIgnored private var silentOrder: [UUID: Int] = [:]
    @ObservationIgnored private var liveEntries: [Direction: Entry] = [:]
    @ObservationIgnored private var serverEntries: [String: Entry] = [:]
    @ObservationIgnored private var serverAliases: [String: String] = [:]
    private struct Response {
        var items = Set<String>()
        var status: String?
    }
    @ObservationIgnored private var serverResponses: [String: Response] = [:]
    private enum Association {
        case output(String), response(String)
    }
    @ObservationIgnored private var associations: [Association] = []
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
    private static let silentWindow = 64
    private static let openSlotLimit = 64
    private static let associationLimit = 4096

    init(mode: SubtitleModel.SessionMode) { self.mode = mode }

    /// Read several times per redraw of the board's header, so it counts in
    /// place rather than building a filtered copy of the board to measure.
    private(set) var entryCount = 0

    private func nextPosition() -> Int {
        sequence += 1
        return sequence
    }

    private func observeVisibility(of entry: Entry, at position: Int? = nil) {
        rowOrder[entry.id] = position ?? nextPosition()
        if entry.isVisible { entryCount += 1 }
        entry.visibilityDidChange = { [weak self] visible in
            self?.entryCount += visible ? 1 : -1
        }
    }

    private func removeEntry(at index: Int) {
        let entry = entries.remove(at: index)
        rowOrder.removeValue(forKey: entry.id)
        entry.visibilityDidChange = nil
        if entry.isVisible { entryCount -= 1 }
        openSlots[entry.id] = nil
        repairRunFlags(at: index)
    }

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
        let visible = entries.lazy.filter { $0.isVisible }
        for entry in visible.suffix(Self.renderedEntryLimit) {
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
    private func turn(_ entry: Entry) -> SessionRecord.Turn {
        SessionRecord.Turn(direction: entry.direction, startedAt: entry.startedAt,
                           transcript: entry.transcript, translation: entry.translation,
                           isAgent: entry.isAgent)
    }

    var turns: [SessionRecord.Turn] { turns(excluding: []) }

    func turns(excluding unheard: Set<UUID>) -> [SessionRecord.Turn] {
        var ordered = archive
        for entry in entries where entry.isVisible && !unheard.contains(entry.id) {
            if let index = openSlots[entry.id] {
                ordered[index] = turn(entry)
            } else {
                ordered.append(turn(entry))
            }
        }
        return ordered.compactMap { $0 }
    }

    func clear() {
        serverEntries.removeAll()
        serverAliases.removeAll()
        serverResponses.removeAll()
        associations.removeAll()
        retiredServerItems.removeAll()
        retiredServerOrder.removeAll()
        for entry in entries { entry.visibilityDidChange = nil }
        entries.removeAll()
        sequence = 0
        rowOrder.removeAll()
        silentOrder.removeAll()
        archive.removeAll()
        openSlots.removeAll()
        pendingAgentTurns.removeAll()
        entryCount = 0
        liveEntries.removeAll()
    }

    // MARK: - events

    /// Applies one event's text. Events that carry none are ignored.
    func apply(_ event: TranslationEvent, from direction: Direction) {
        if mode == .transcribe {
            switch event.payload {
            case .translation, .translationComplete, .translationDelta, .itemLinked, .responseOpened:
                return
            default: break
            }
        }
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
        // A late server turn inserted before this card repairs both neighbours.
        if let previous = entries.last {
            entry.continuesRun = previous.speaker == entry.speaker
            entry.startsNewSpeaker = previous.speaker != entry.speaker
        }
        observeVisibility(of: entry)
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
            removeEntry(at: index)
            return
        }
        entry.isComplete = true
        trimResidentEntries()
    }

    /// Keeps observation and layout metadata bounded on multi-hour calls.
    /// Reserve a position for each unfinished turn we pass. Its final
    /// translation may arrive after hundreds of turns on the other side.
    private func trimResidentEntries() {
        // Batch pruning even if the whole stream is silent and the board
        // itself never fills. This also bounds aliases and response mappings.
        if silentOrder.count > 2 * Self.silentWindow || associations.count > Self.associationLimit {
            pruneServerEntries()
        }
        guard entries.count > Self.residentEntryLimit else { return }
        let window = entries.prefix(100 + openSlots.count)
        // A provider may omit every translation. Keep a limited number of
        // older turns editable in addition to the recent resident window.
        let editable = Set(window.reversed().lazy.filter { !$0.isComplete && $0.isVisible }
            .prefix(Self.openSlotLimit).map(\.id))
        var retained: [Entry] = []
        for entry in window {
            if editable.contains(entry.id) || liveEntries[entry.direction] === entry
                || pendingAgentTurns.contains(entry.id) {
                if openSlots[entry.id] == nil {
                    openSlots[entry.id] = archive.count
                    archive.append(nil)
                }
                retained.append(entry)
                continue
            }
            entry.visibilityDidChange = nil
            rowOrder.removeValue(forKey: entry.id)
            let slot = openSlots.removeValue(forKey: entry.id)
            guard entry.isVisible else { continue }
            if let slot { archive[slot] = turn(entry) } else { archive.append(turn(entry)) }
        }
        entries.replaceSubrange(window.indices, with: retained)
        pruneServerEntries()
        for index in 0...retained.count { repairRunFlags(at: index) }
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
            guard !retiredServerItems.contains(outputKey) else { return }
            if retiredServerItems.contains(sourceKey) {
                // Ignore the rest of a response linked to an expired source,
                // including an output that arrived just before its link.
                if let old = serverEntries.removeValue(forKey: outputKey) {
                    discardOutput(old)
                    noteLiveTextChanged()
                }
                retireServerItem(outputKey)
                return
            }
            let old = serverEntries[outputKey]
            let target = serverEntry(sourceKey, direction: direction)
            if let old, old !== target {
                if !old.translation.isEmpty { target.translation = old.translation }
                target.translationComplete = target.translationComplete || old.translationComplete
                if let status = old.responseStatus { target.responseStatus = status }
                serverEntries.removeValue(forKey: outputKey)
                discardOutput(old)
            }
            if serverAliases.updateValue(sourceKey, forKey: outputKey) == nil {
                associations.append(.output(outputKey))
            }
            updateServerCompletion(target)
            noteLiveTextChanged()
            trimResidentEntries()
            return
        }

        if case .responseFinished(let status) = event, identity.itemID == nil {
            guard let responseKey else { return }
            rememberResponse(responseKey)
            serverResponses[responseKey]?.status = status
            for key in serverResponses[responseKey]?.items ?? [] {
                guard let entry = serverEntries[serverAliases[key] ?? key] else { continue }
                entry.responseStatus = status
                updateServerCompletion(entry)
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
            rememberResponse(responseKey)
            serverResponses[responseKey]?.items.insert(rawKey)
            if let status = serverResponses[responseKey]?.status { entry.responseStatus = status }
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

    private func discardOutput(_ entry: Entry) {
        silentOrder.removeValue(forKey: entry.id)
        if let index = entries.lastIndex(where: { $0 === entry }) { removeEntry(at: index) }
    }

    private func rememberResponse(_ key: String) {
        if serverResponses[key] == nil {
            serverResponses[key] = Response()
            associations.append(.response(key))
        }
    }

    private func serverEntry(_ key: String, direction: Direction) -> Entry {
        if let entry = serverEntries[key] { return entry }
        let entry = Entry(direction: direction)
        silentOrder[entry.id] = nextPosition()
        serverEntries[key] = entry
        return entry
    }

    private func updateServerCompletion(_ entry: Entry) {
        entry.isComplete = entry.sourceComplete && (mode == .transcribe
            || entry.translationComplete || entry.responseStatus != nil)
        placeServerEntry(entry)
    }

    /// A speech boundary exposes its timing on an open card. Once either
    /// final is empty, waiting for the other side must not keep a blank card
    /// on the board. A later correction uses the original opening position,
    /// even if several such corrections arrive in reverse order.
    private func placeServerEntry(_ entry: Entry) {
        let id = entry.id
        if entry.isEmpty, openSlots[id] == nil {
            if let position = rowOrder[id] { silentOrder[id] = position }
            if entry.sourceComplete || entry.translationComplete || entry.responseStatus != nil || entry.isComplete {
                if !entry.transcript.isEmpty { entry.transcript = "" }
                if !entry.translation.isEmpty { entry.translation = "" }
                if rowOrder[id] != nil, let index = entries.lastIndex(where: { $0 === entry }) {
                    removeEntry(at: index)
                }
                return
            }
        }
        guard let position = silentOrder[id] else { return }
        if entry.isVisible { silentOrder.removeValue(forKey: id) }
        guard rowOrder[id] == nil else { return }
        let index = position == sequence ? entries.count :
            entries.firstIndex { (rowOrder[$0.id] ?? 0) > position } ?? entries.count
        observeVisibility(of: entry, at: position)
        entries.insert(entry, at: index)
        repairRunFlags(at: index)
        repairRunFlags(at: index + 1)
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
            placeServerEntry(entry)
        }
        trimResidentEntries()
    }

    private func retireServerItem(_ key: String) {
        guard retiredServerItems.insert(key).inserted else { return }
        retiredServerOrder.append(key)
        if retiredServerOrder.count > 4096 {
            retiredServerItems.subtract(retiredServerOrder.prefix(256))
            retiredServerOrder.removeFirst(256)
        }
    }

    private func pruneServerEntries() {
        // One source can receive arbitrarily many output and response IDs
        // without adding a single new row. Evict old associations in batches.
        if associations.count > Self.associationLimit {
            let batch = Self.associationLimit / 8
            for association in associations.prefix(batch) {
                switch association {
                case .output(let key):
                    serverAliases.removeValue(forKey: key)
                    retireServerItem(key)
                case .response(let key):
                    serverResponses.removeValue(forKey: key)
                }
            }
            associations.removeFirst(batch)
        }
        let cutoff = sequence - Self.silentWindow
        let stale = silentOrder.filter { $0.value <= cutoff }
        for id in stale.keys { silentOrder.removeValue(forKey: id) }
        if stale.keys.contains(where: { rowOrder[$0] != nil }) {
            for index in entries.indices.reversed() where stale[entries[index].id] != nil {
                removeEntry(at: index)
            }
        }
        let expired = serverEntries.compactMap { key, entry in
            rowOrder[entry.id] == nil && silentOrder[entry.id] == nil ? key : nil
        }
        for key in expired {
            serverEntries.removeValue(forKey: key)
            retireServerItem(key)
        }
        for (alias, key) in serverAliases where serverEntries[key] == nil {
            serverAliases.removeValue(forKey: alias)
            retireServerItem(alias)
        }
        serverResponses = serverResponses.compactMapValues { response in
            // A terminal status can arrive ahead of the first item.
            guard !response.items.isEmpty else { return response }
            let items = response.items.filter { serverEntries[serverAliases[$0] ?? $0] != nil }
            return items.isEmpty ? nil : Response(items: items, status: response.status)
        }
        associations.removeAll { association in
            switch association {
            case .output(let key): serverAliases[key] == nil
            case .response(let key): serverResponses[key] == nil
            }
        }
    }

    // MARK: - agent turns

    /// The agent's turn on the board, on our side: what the far end heard
    /// as the translation, and its gloss in our language under it.
    func appendAgentTurn(_ turn: CallAgent.Turn) {
        pendingAgentTurns.insert(turn.id)
        let entry = Entry(id: turn.id, direction: .local, transcript: turn.gloss,
                          translation: turn.say, isComplete: true)
        entry.isAgent = true
        entry.sourceComplete = true
        entry.translationComplete = true
        observeVisibility(of: entry)
        entries.append(entry)
        repairRunFlags(at: entries.count - 1)
        noteLiveTextChanged()
        trimResidentEntries()
    }

    func updateAgentTurn(_ previous: CallAgent.Turn, to next: CallAgent.Turn) {
        guard pendingAgentTurns.contains(previous.id),
              let entry = entries.last(where: { $0.id == previous.id }) else { return }
        entry.translation = next.say
        entry.transcript = next.gloss
        noteLiveTextChanged()
    }

    func confirmAgentTurn(_ turn: CallAgent.Turn) {
        guard pendingAgentTurns.remove(turn.id) != nil else { return }
        // An earlier autosave could have excluded this reply.
        onChange?()
    }

    /// A turn the far end never heard — synthesis failed or was cut off
    /// before its first sound — comes off the board again.
    func withdrawAgentTurn(_ turn: CallAgent.Turn) {
        guard pendingAgentTurns.remove(turn.id) != nil,
              let index = entries.lastIndex(where: { $0.id == turn.id }) else { return }
        removeEntry(at: index)
        noteLiveTextChanged()
    }

    #if DEBUG
    /// Fills the board in one go. See `SubtitleModel.seedSampleBoard`.
    func seed(_ sample: [Entry]) {
        clear()
        entries = sample
        for entry in entries { observeVisibility(of: entry) }
        if let open = entries.last(where: { !$0.isComplete }) {
            liveEntries[open.direction] = open
        }
        // Built here in one go rather than grown through `liveEntry`, so the
        // run flags it would have written are filled in after the fact.
        for index in entries.indices { repairRunFlags(at: index) }
    }
    #endif
}
