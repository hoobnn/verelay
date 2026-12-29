import Foundation

/// Streams the first response immediately. Interleaved later responses wait
/// until its audio is complete and actually drained, so PCM never interleaves.
///
/// Also enforces strict single-owner playback on the shared local output ring
/// between user translation audio and AI agent speech on one serial queue:
/// user translation immediately preempts active agent playback, while agent
/// speech arriving while user translation is still playing waits in
/// `pendingAgent` rather than mixing owners in `TranslationPlayer`. Each
/// turn settles once after the render thread consumes its first frame or
/// the pending turn is dropped before it can reach the player.
nonisolated final class ResponseAudioRouter: @unchecked Sendable {
    private enum LaneOwner { case none, translation, agent }
    private struct PendingAgentTurn {
        let turn: Int
        var chunks: [Data]
        var bytes: Int
        var closed: Bool
        var onSettled: (@Sendable (Bool) -> Void)?
    }
    private typealias DropCallback = @Sendable (Bool) -> Void

    private let queue = DispatchQueue(label: "com.ikuyu.verelay.response-audio")
    private weak var player: TranslationPlayer?
    private var owner: LaneOwner = .none
    private var unidentifiedOpen = false
    private var suppressUnidentified = false
    private var activeAgentTurn: Int?
    private var scheduledTurn = 0
    private var suppressedAgentTurn = 0
    private var retiredAgentTurn = 0
    private var pendingAgent: [PendingAgentTurn] = []
    private var pendingAgentBytes = 0
    private var active: String?
    private var order: [String] = []
    private var pending: [String: [Data]] = [:]
    private var ended = Set<String>()
    private var retired = Set<String>()
    private var retiredOrder: [String] = []
    private var sourceStops: [String: ContinuousClock.Instant] = [:]
    private var outputSources: [String: String] = [:]
    private var reported = Set<String>()
    /// Responses already open when the human gave the agent the floor.
    private var openAtHandBack = Set<String>()
    // Text and audio can have distinct lifetimes. For example Doubao
    // identifies source text before it delivers any (untagged) audio.
    private var recentItems = Set<String>()
    private var recentItemOrder: [String] = []
    private var itemsAtHandBack = Set<String>()
    private var pendingBytes = 0
    private static let budget = 15 * 24_000 * 2

    init(player: TranslationPlayer) {
        self.player = player
        let upstream = player.onPlaybackChange
        player.onPlaybackChange = { [weak self] playing in
            upstream?(playing)
            if !playing {
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    let drops = self.advanceIfDrained()
                    Self.fireDrops(drops)
                }
            }
        }
    }

    func accept(_ identity: TranslationEvent.Identity, event: TranslationEvent) {
        let drops: [DropCallback] = queue.sync {
            if let item = identity.itemID {
                let key = identity.streamID + "/" + item
                if recentItems.insert(key).inserted {
                    recentItemOrder.append(key)
                    if recentItemOrder.count > 2048 { recentItems.remove(recentItemOrder.removeFirst()) }
                }
            }
            if case .itemLinked(let output, let source) = event {
                if outputSources.count >= 2048 { outputSources.removeAll() }
                outputSources[identity.streamID + "/" + output] = identity.streamID + "/" + source
                return []
            }
            if case .speechStopped = event, let source = identity.itemID {
                if sourceStops.count >= 2048 { sourceStops.removeAll() }
                sourceStops[identity.streamID + "/" + source] = .now
                return []
            }
            guard let id = identity.responseID ?? identity.itemID else { return [] }
            let key = identity.streamID + "/" + id
            guard !retired.contains(key) else { return [] }
            switch event {
            case .responseOpened:
                if active != key, pending[key] == nil {
                    order.append(key)
                    pending[key] = []
                }
                return advanceIfDrained()
            case .audio(let data):
                guard !ended.contains(key) else { return [] }
                advanceTranslationResponses()
                // Detect a brand-new response by first PCM arrival, not by
                // `active`/`pending` membership — `.responseOpened` already
                // registers `key` before any audio arrives.
                let isFirstAudio = reported.insert(key).inserted
                var drops = claimForUserTranslation(
                    isNewSentence: isFirstAudio && !openAtHandBack.contains(key)
                )
                if isFirstAudio, let output = identity.itemID,
                   let source = outputSources[identity.streamID + "/" + output],
                   let stopped = sourceStops[source] {
                    BridgeLog.audio.notice(
                        "segment timing response=\(key) source=\(source) stop-event to first audio "
                            + "receipt=\(String(describing: stopped.duration(to: .now))) (not hardware latency)"
                    )
                }
                let playingBytes = Int((player?.queuedTranslationSeconds ?? 0) * 48_000)
                guard pendingBytes + playingBytes + data.count <= Self.budget else {
                    if active == key {
                        ended.insert(key)
                        if retired.insert(key).inserted { retiredOrder.append(key) }
                    } else { discard(key) }
                    player?.onWarning?("audio.backlog")
                    drops += advanceIfDrained()
                    return drops
                }
                if active == nil { active = key }
                if active == key {
                    if isFirstAudio { player?.responseEnded() }
                    player?.enqueue(data)
                } else {
                    if pending[key] == nil { order.append(key) }
                    pending[key, default: []].append(data)
                    pendingBytes += data.count
                }
                return drops
            case .audioComplete:
                guard active == key || pending[key] != nil else { discard(key); return [] }
                ended.insert(key)
                return advanceIfDrained()
            case .responseFinished(let status):
                if status != "completed" {
                    if active == key {
                        // An opened response can be cancelled before it ever
                        // contributed PCM. Another source still owns the ring.
                        if owner == .translation, reported.contains(key) {
                            player?.flush()
                            player?.responseEnded()
                        }
                        active = nil
                    }
                    discard(key)
                } else if active == key || pending[key] != nil { ended.insert(key) }
                else { discard(key) }
                return advanceIfDrained()
            default: return []
            }
        }
        Self.fireDrops(drops)
    }

    /// Streams un-identified translation audio (e.g. Doubao) directly into the
    /// player so consecutive sentences keep continuous catch-up speed scaling.
    func enqueueUnidentified(_ data: Data) {
        let drops: [DropCallback] = queue.sync {
            guard !suppressUnidentified else { return [] }
            let startingSentence = !unidentifiedOpen
            let drops = claimForUserTranslation(isNewSentence: startingSentence)
            if startingSentence, active == nil {
                player?.responseEnded()
            }
            unidentifiedOpen = true
            player?.enqueue(data)
            return drops
        }
        Self.fireDrops(drops)
    }

    /// An untagged sentence end closes only untagged audio. A stream end
    /// also closes outstanding identified responses so queued AI speech
    /// can follow after the player's existing PCM drains.
    func endTranslationAudio(entireStream: Bool) {
        let drops: [DropCallback] = queue.sync {
            guard entireStream || unidentifiedOpen else { return [] }
            unidentifiedOpen = false
            suppressUnidentified = false
            if entireStream {
                if let active { ended.insert(active) }
                for key in order { ended.insert(key) }
            }
            if owner == .translation { player?.responseEnded() }
            return advanceIfDrained()
        }
        Self.fireDrops(drops)
    }

    /// Reserve the user's place even when the provider has opened a response
    /// but its first audio is still in flight. A later sentence still preempts.
    func handBack() {
        queue.sync {
            itemsAtHandBack = recentItems
            openAtHandBack = Set(order)
            if let active { openAtHandBack.insert(active) }
            if !openAtHandBack.isEmpty, owner == .none { owner = .translation }
        }
    }

    /// Text is batched separately and can arrive after the player has
    /// drained. Keep the handback snapshot until the next handback.
    func wasOpenAtHandBack(_ identity: TranslationEvent.Identity) -> Bool {
        queue.sync {
            let prefix = identity.streamID + "/"
            if let response = identity.responseID, openAtHandBack.contains(prefix + response) { return true }
            guard let item = identity.itemID else { return false }
            let key = prefix + item
            if openAtHandBack.contains(key) || itemsAtHandBack.contains(key) { return true }
            return outputSources[key].map { itemsAtHandBack.contains($0) } == true
        }
    }

    /// Only the first accepted chunk of a turn needs a render receipt.
    /// The player resolves it even when a synchronous interrupt races a render.
    private func queueAgentPCM(_ data: Data, turn: Int, onSettled: DropCallback?) -> Bool {
        let receipt = turn > scheduledTurn ? onSettled : nil
        guard player?.enqueue(data, turn: turn, onFirstRender: receipt) == true else { return false }
        scheduledTurn = max(scheduledTurn, turn)
        return true
    }

    func enqueueAgentAudio(
        _ data: Data,
        turn: Int,
        onSettled: @escaping @Sendable (Bool) -> Void
    ) -> CallAgent.AudioDelivery {
        let (delivery, drops): (CallAgent.AudioDelivery, [DropCallback]) = queue.sync {
            guard turn > retiredAgentTurn, turn > suppressedAgentTurn else { return (.rejected, []) }
            let drops = advanceIfDrained()
            // `advanceIfDrained()` already cleared `.translation` if the player
            // had drained; checking `owner` directly avoids a second `isPlaying`
            // read that could let chunk 2 overtake a still-pending chunk 1.
            if owner == .translation {
                if let index = pendingAgent.firstIndex(where: { $0.turn == turn }) {
                    guard pendingAgentBytes + data.count <= Self.budget else {
                        suppressedAgentTurn = max(suppressedAgentTurn, turn)
                        player?.onWarning?("audio.backlog")
                        return (.rejected, drops)
                    }
                    pendingAgent[index].chunks.append(data)
                    pendingAgent[index].bytes += data.count
                    pendingAgentBytes += data.count
                    return (.queued, drops)
                }
                guard pendingAgentBytes + data.count <= Self.budget else {
                    suppressedAgentTurn = max(suppressedAgentTurn, turn)
                    player?.onWarning?("audio.backlog")
                    return (.rejected, drops)
                }
                pendingAgent.append(.init(
                    turn: turn, chunks: [data], bytes: data.count,
                    closed: false, onSettled: onSettled
                ))
                pendingAgentBytes += data.count
                return (.queued, drops)
            }
            if owner != .agent || activeAgentTurn != turn {
                player?.responseEnded()
                owner = .agent
                activeAgentTurn = turn
            }
            let accepted = queueAgentPCM(data, turn: turn, onSettled: onSettled)
            return (accepted ? .queued : .rejected, drops)
        }
        Self.fireDrops(drops)
        return delivery
    }

    func agentSpeechEnded(turn: Int? = nil) {
        queue.sync {
            if let turn, let index = pendingAgent.firstIndex(where: { $0.turn == turn }) {
                pendingAgent[index].closed = true
                return
            }
            if turn == nil || activeAgentTurn == turn {
                activeAgentTurn = nil
                if owner == .agent {
                    player?.responseEnded()
                    if player?.isPlaying != true { owner = .none }
                }
            }
        }
    }

    /// Global Skip Translation: interrupts every source on this lane without
    /// un-retiring already preempted agent turns, settling any dropped deferred
    /// agent turns as unheard.
    func interrupt() {
        let drops: [DropCallback] = queue.sync {
            clearTranslationResponses()
            let drops = retireAgentTurns(through: nil)
            if unidentifiedOpen { suppressUnidentified = true }
            owner = .none
            player?.flush()
            player?.responseEnded()
            return drops
        }
        Self.fireDrops(drops)
    }

    /// Interrupts only AI agent playback and queued agent turns up to `turn`
    /// (or all agent turns when `nil`), preserving any active or draining user
    /// translation audio.
    func interruptAgent(through turn: Int? = nil) {
        let drops: [DropCallback] = queue.sync {
            let target = turn.map { max(retiredAgentTurn, $0) }
            let drops = retireAgentTurns(through: target)
            guard owner == .agent else { return drops }
            if let target, let active = activeAgentTurn, active > target {
                return drops
            }
            BridgeLog.audio.notice("interrupting agent playback")
            owner = .none
            activeAgentTurn = nil
            player?.flush()
            player?.responseEnded()
            return drops
        }
        Self.fireDrops(drops)
    }

    /// Interrupts only translation streams (on translation socket reconnect),
    /// preserving any ongoing AI agent speech on the shared local lane.
    func interruptTranslation() {
        let drops: [DropCallback] = queue.sync {
            clearTranslationResponses()
            unidentifiedOpen = false
            suppressUnidentified = false
            guard owner == .translation else { return [] }
            BridgeLog.audio.notice("interrupting translation playback for stream restart")
            owner = .none
            player?.flush()
            player?.responseEnded()
            return promotePendingAgentIfIdle()
        }
        Self.fireDrops(drops)
    }

    private func claimForUserTranslation(isNewSentence: Bool) -> [DropCallback] {
        var drops: [DropCallback] = []
        if owner == .agent {
            BridgeLog.audio.notice("preempting agent playback for user translation")
            player?.flush()
            player?.responseEnded()
            drops = retireAgentTurns(through: nil)
        } else if isNewSentence, !pendingAgent.isEmpty {
            // A fresh user utterance supersedes any AI reply still waiting
            // behind previous draining audio; trailing chunks of an already-open
            // pre-handback sentence do not retire queued post-handback replies.
            BridgeLog.audio.notice("retiring queued agent speech for new user translation")
            drops = retireAgentTurns(through: nil)
        }
        owner = .translation
        return drops
    }

    private func clearTranslationResponses() {
        if let active { discard(active) }
        for key in order { discard(key) }
        active = nil
    }

    private func retireAgentTurns(through target: Int?) -> [DropCallback] {
        if let target {
            retiredAgentTurn = max(retiredAgentTurn, target)
            if let active = activeAgentTurn, active <= target {
                activeAgentTurn = nil
            }
        } else if let active = activeAgentTurn {
            retiredAgentTurn = max(retiredAgentTurn, active)
            activeAgentTurn = nil
        }
        var drops: [DropCallback] = []
        var kept: [PendingAgentTurn] = []
        var keptBytes = 0
        for entry in pendingAgent {
            if target == nil || entry.turn <= target! {
                retiredAgentTurn = max(retiredAgentTurn, entry.turn)
                if let cb = entry.onSettled { drops.append(cb) }
            } else {
                kept.append(entry)
                keptBytes += entry.bytes
            }
        }
        pendingAgent = kept
        pendingAgentBytes = keptBytes
        return drops
    }

    private func advanceTranslationResponses() {
        if let active {
            guard ended.contains(active),
                  !reported.contains(active) || player?.isPlaying != true else { return }
            discard(active)
            self.active = nil
        }
        while active == nil, !order.isEmpty {
            let key = order.removeFirst()
            let chunks = pending.removeValue(forKey: key) ?? []
            pendingBytes -= chunks.reduce(0) { $0 + $1.count }
            guard !retired.contains(key) else { continue }
            active = key
            if !chunks.isEmpty {
                player?.responseEnded()
                for chunk in chunks { player?.enqueue(chunk) }
            }
            if ended.contains(key), chunks.isEmpty || player?.isPlaying != true {
                discard(key)
                active = nil
            }
        }
    }

    private func promotePendingAgentIfIdle() -> [DropCallback] {
        guard owner != .translation || (active == nil && order.isEmpty && !unidentifiedOpen),
              player?.isPlaying != true else { return [] }
        let queued = pendingAgent
        pendingAgent.removeAll()
        pendingAgentBytes = 0
        var drops: [DropCallback] = []
        var valid: [PendingAgentTurn] = []
        for entry in queued {
            if entry.turn > retiredAgentTurn {
                valid.append(entry)
            } else if let cb = entry.onSettled {
                drops.append(cb)
            }
        }
        guard !valid.isEmpty else {
            if owner == .translation || (owner == .agent && activeAgentTurn == nil) {
                owner = .none
            }
            return drops
        }
        owner = .agent
        var anyAccepted = false
        for entry in valid {
            player?.responseEnded()
            var turnAccepted = false
            for chunk in entry.chunks {
                if queueAgentPCM(chunk, turn: entry.turn, onSettled: entry.onSettled) { turnAccepted = true }
            }
            if turnAccepted { anyAccepted = true }
            if entry.closed {
                player?.responseEnded()
                activeAgentTurn = nil
            } else {
                activeAgentTurn = entry.turn
            }
            if !turnAccepted, let cb = entry.onSettled {
                drops.append(cb)
            }
        }
        if !anyAccepted, activeAgentTurn == nil, player?.isPlaying != true {
            owner = .none
        }
        return drops
    }

    private func advanceIfDrained() -> [DropCallback] {
        advanceTranslationResponses()
        return promotePendingAgentIfIdle()
    }

    private func discard(_ key: String) {
        pendingBytes -= (pending.removeValue(forKey: key) ?? []).reduce(0) { $0 + $1.count }
        order.removeAll { $0 == key }
        ended.remove(key)
        reported.remove(key)
        if retired.insert(key).inserted { retiredOrder.append(key) }
        while retiredOrder.count > 4096 { retired.remove(retiredOrder.removeFirst()) }
    }

    private static func fireDrops(_ drops: [DropCallback]) {
        for callback in drops { callback(false) }
    }

    var activeResponseForTesting: String? { queue.sync { active } }
    var pendingBytesForTesting: Int { queue.sync { pendingBytes } }
}
