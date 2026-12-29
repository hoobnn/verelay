import AVFoundation
import Foundation
import Synchronization

/// Coalesces socket text deltas into one main-actor delivery per display
/// frame. Audio bypasses the batch entirely and goes straight to playback.
nonisolated final class TranslationEventBatcher: @unchecked Sendable {
    private let deliver: @MainActor @Sendable ([TranslationEvent]) -> Void
    private let deliverAudio: @Sendable (Data) -> Void
    private let audioEvent: @Sendable (TranslationEvent) -> Void

    private struct Inbox {
        var events: [TranslationEvent] = []
        var deadline: DispatchTime?
        var closed = false
    }
    private let inbox = Mutex(Inbox())

    init(
        label: String,
        deliver: @escaping @MainActor @Sendable ([TranslationEvent]) -> Void,
        deliverAudio: @escaping @Sendable (Data) -> Void,
        audioEvent: @escaping @Sendable (TranslationEvent) -> Void = { _ in }
    ) {
        self.deliver = deliver
        self.deliverAudio = deliverAudio
        self.audioEvent = audioEvent
    }

    func submit(_ event: TranslationEvent) {
        if case .audio(let data) = event.payload {
            guard !inbox.withLock({ $0.closed }) else { return }
            audioEvent(event)
            if case .identified = event { return }
            deliverAudio(data)
            return
        }
        // Leave every accepted event in the inbox until the main actor
        // consumes it. A queued main-actor task must not own a detached batch
        // that stop() can no longer reach.
        let (accepted, deadline) = inbox.withLock { box -> (Bool, DispatchTime?) in
            guard !box.closed else { return (false, nil) }
            box.events.append(event)
            let target: DispatchTime = isTerminal(event) ? .now() : .now() + .milliseconds(16)
            if let pending = box.deadline, pending <= target { return (true, nil) }
            box.deadline = target
            return (true, target)
        }
        guard accepted else { return }
        // A synchronous router observation can wait for a player. The final
        // text must already be available to a concurrent stop before that.
        audioEvent(event)
        if let deadline {
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
                self?.flush(ifScheduledFor: deadline)
            }
        }
    }

    @MainActor
    func flush(closing: Bool = false, ifScheduledFor deadline: DispatchTime? = nil) {
        let events = inbox.withLock { box -> [TranslationEvent] in
            if let deadline, deadline != box.deadline { return [] }
            if closing { box.closed = true }
            box.deadline = nil
            let events = box.events
            box.events = []
            return events
        }
        if !events.isEmpty { deliver(events) }
    }

    private func isTerminal(_ event: TranslationEvent) -> Bool {
        switch event.payload {
        case .transcriptComplete, .translationComplete, .failed,
             .finished, .sessionReady, .responseFinished, .itemLinked, .streamStarted:
            return true
        default:
            return false
        }
    }

}

/// Thread-safe indirection that keeps decoded speech off the main actor.
nonisolated final class TranslationPlaybackPath: @unchecked Sendable {
    private let lock = NSLock()
    private var player: TranslationPlayer?
    private var responseRouter: ResponseAudioRouter?
    private var generation = 0
    private final class Callback: @unchecked Sendable { weak var owner: TranslationPlaybackPath? }
    private let callback: Callback
    private let originalQueue: RealtimeAudioQueue
    // Read and replaced only on the original-lane worker, in queue order.
    private weak var originalPlayer: TranslationPlayer?

    init() {
        let callback = Callback()
        self.callback = callback
        originalQueue = RealtimeAudioQueue(label: "com.ikuyu.verelay.playback-handoff", maximumAge: 0.25) {
            [weak callback] buffer in
            callback?.owner?.playOriginal(buffer)
        } onDrop: { count in
            BridgeLog.audio.notice("playback handoff dropped \(count) stale/full buffers")
        }
        callback.owner = self
    }

    var token: Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    func install(_ player: TranslationPlayer?) {
        lock.lock()
        originalQueue.invalidate { [weak self, weak player] in self?.originalPlayer = player }
        let previous = self.player
        self.player = player
        responseRouter = player.map { ResponseAudioRouter(player: $0) }
        generation &+= 1
        lock.unlock()
        if previous !== player { previous?.stop() }
    }

    /// What the installed player is given to play; nil without one.
    var playbackReference: PlaybackReference? {
        lock.lock()
        let player = self.player
        lock.unlock()
        return player?.playbackReference
    }

    private func router(for token: Int?) -> ResponseAudioRouter? {
        lock.lock()
        defer { lock.unlock() }
        guard token == nil || token == generation else { return nil }
        return responseRouter
    }

    func enqueue(_ data: Data, token: Int? = nil) {
        router(for: token)?.enqueueUnidentified(data)
    }

    func enqueueAgentAudio(
        _ data: Data,
        turn: Int,
        token: Int? = nil,
        onSettled: @escaping @Sendable (Bool) -> Void
    ) -> CallAgent.AudioDelivery {
        router(for: token)?.enqueueAgentAudio(
            data, turn: turn, onSettled: onSettled
        ) ?? .rejected
    }

    func agentSpeechEnded(turn: Int? = nil, token: Int? = nil) {
        router(for: token)?.agentSpeechEnded(turn: turn)
    }

    func handBack(token: Int) {
        router(for: token)?.handBack()
    }

    func wasOpenAtHandBack(_ event: TranslationEvent) -> Bool {
        guard case .identified(let identity, _) = event else { return false }
        return router(for: nil)?.wasOpenAtHandBack(identity) == true
    }

    func interruptAgent(through turn: Int? = nil, token: Int? = nil) {
        router(for: token)?.interruptAgent(through: turn)
    }

    func setVolumes(original: Float, translation: Float, holdsTranslation: Bool = false) {
        lock.lock()
        let player = self.player
        lock.unlock()
        player?.setVolumes(original: original, translation: translation,
                           holdsTranslation: holdsTranslation)
    }

    func enqueueOriginal(_ buffer: CapturedAudio) { originalQueue.enqueue(buffer) }

    func enqueueOriginal(_ buffer: AVAudioPCMBuffer, holdsOriginal: Bool = false) {
        originalQueue.enqueue(buffer, holdsOriginal: holdsOriginal)
    }

    private func playOriginal(_ buffer: AVAudioPCMBuffer) {
        originalPlayer?.enqueueStagedOriginal(buffer, holdsOriginal: originalQueue.handlingHoldsOriginal)
    }

    func audioEvent(_ event: TranslationEvent, token: Int? = nil) {
        lock.lock()
        guard token == nil || token == generation else { lock.unlock(); return }
        let player = self.player
        let router = responseRouter
        lock.unlock()
        if case .identified(let identity, let payload) = event {
            router?.accept(identity, event: payload)
            return
        }
        switch event {
        case .audioComplete:
            router?.endTranslationAudio(entireStream: false)
        case .audioStreamEnded, .sessionReady, .failed, .finished:
            router?.endTranslationAudio(entireStream: true)
        case .streamStarted:
            router?.interruptTranslation()
        case .speechStopped:
            player?.speechStopped()
        default: break
        }
    }

    func drainRenderedSpeech() {
        lock.lock()
        let player = self.player
        lock.unlock()
        player?.drainRenderedSpeech()
    }

    func confirmRenderedSpeech() {
        lock.lock()
        let player = self.player
        lock.unlock()
        player?.confirmRenderedSpeech()
    }

    func interrupt() {
        lock.lock()
        let player = self.player
        let router = responseRouter
        lock.unlock()
        if let router { router.interrupt() } else { player?.flush() }
    }

    func stop() { install(nil) }
}
