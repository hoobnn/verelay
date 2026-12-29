import os
import AppKit
import Foundation
import Network

/// What a client tells its `TranslationSocket`, and hears from it. Every
/// method is called on the socket's queue.
nonisolated protocol TranslationSocketDelegate: AnyObject, Sendable {
    /// The request for a new connection, or nil if the settings make none.
    func socketRequest() -> URLRequest?
    /// The frame that opens the session named `sessionID`.
    func socketOpeningFrame(sessionID: String) -> URLSessionWebSocketTask.Message
    /// One chunk of audio as the service takes it.
    func socketFrame(audio: Data, sessionID: String) -> URLSessionWebSocketTask.Message
    func socketReceived(_ message: URLSessionWebSocketTask.Message)
    /// The stream is being cut; what is still open ends here.
    func socketWillDrop()
    /// The session is over for good, with a reason for the user.
    func socketFailed(_ message: String)
}

/// One FIFO covers both the handshake and a slow or disconnected transport.
/// Keep the original PCM until a socket takes it: an encoded frame can contain
/// the old session's ID. Once handed to send, its delivery is uncertain, so
/// never put it back on reconnect. The owner serializes every access.
nonisolated struct TranslationAudioBuffer: Sendable {
    let budget: Int
    private var storage: [Data] = []
    private var head = 0
    var chunks: ArraySlice<Data> { storage[head...] }
    private(set) var bytes = 0
    private(set) var discardedBytes = 0

    init(budget: Int) {
        precondition(budget > 0)
        self.budget = budget
    }

    /// Returns true if any earlier audio had to be discarded.
    @discardableResult
    mutating func append(_ pcm: Data) -> Bool {
        guard !pcm.isEmpty else { return false }
        let before = bytes
        let chunk = pcm.count > budget ? Data(pcm.suffix(budget)) : pcm
        while bytes + chunk.count > budget { _ = popFirst() }
        storage.append(chunk)
        bytes += chunk.count
        let dropped = before + pcm.count - bytes
        discardedBytes += dropped
        return dropped > 0
    }

    mutating func popFirst() -> Data? {
        guard head < storage.count else { return nil }
        let chunk = storage[head]
        // Release the PCM immediately. Compact occasionally rather than
        // shifting a whole backlog for every send or discarded chunk.
        storage[head] = Data()
        head += 1
        if head == storage.count {
            storage.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 64, head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
        bytes -= chunk.count
        return chunk
    }

    mutating func removeAll() {
        storage.removeAll()
        head = 0
        bytes = 0
        discardedBytes = 0
    }

    /// Only unsent PCM has a known outcome. Do not include the frame
    /// already handed to the transport when a connection was lost.
    func setupFailure(_ reason: String, label: String, sampleRate: Int) -> String {
        let lane = label == "unspecified" ? "" : "[\(label)] "
        let ms = Int((Double(bytes + discardedBytes) * 500 / Double(sampleRate)).rounded())
        let detail = ms > 0 ? " \(ms) ms of audio could not be sent." : ""
        return lane + reason + detail
    }
}

/// The connection under a translation client: opening, keeping alive,
/// reopening, and carrying audio across the gaps. What the frames mean is the
/// client's business.
///
/// Shared by the Doubao and OpenAI clients. Qwen's client predates it and
/// Gemini's rotates sessions and refreshes tokens mid-stream, so both keep
/// their own.
///
/// All mutable state is confined to `queue`.
nonisolated final class TranslationSocket: @unchecked Sendable {
    struct Options: Sendable {
        /// Named in the log and in messages to the user.
        var service: String
        /// Audio kept across a gap or behind a slow link, oldest dropped first.
        var replayBudgetBytes: Int
        /// Mono Int16 PCM rate, for reporting how much speech could not be sent.
        var sampleRate: Int = 16_000
        /// Pongs alone do not acknowledge the service's configuration.
        var handshakeTimeout: TimeInterval = 10
        var dormantAfter: TimeInterval = 10
        /// How long a finished session may take to flush.
        var finishTimeout: TimeInterval = 5
        /// What to check when the service refuses the connection.
        var refusalAdvice: String
    }

    // Timings mirror `QwenTranslationClient`'s; see there for how they were
    // chosen.
    private static let pingInterval: TimeInterval = 5
    private static let pongTimeout: TimeInterval = 9
    private static let maximumReconnectDelay: TimeInterval = 8
    /// Limit consecutive attempts without a configuration acknowledgement.
    private static let earlyRetryLimit = 3

    let queue: DispatchQueue
    weak var delegate: (any TranslationSocketDelegate)?

    private let options: Options
    private let label: String
    private let urlSession: URLSession
    private let failed = OSAllocatedUnfairLock(initialState: false)

    private(set) var sessionID = ""
    private(set) var isStarted = false
    private(set) var isClosing = false
    private var isRetired = false
    private var isDormant = false
    private var isReconnecting = false
    /// A session has worked before, so the account and key are good.
    private(set) var everStarted = false
    private var reconnectAttempts = 0

    private var task: URLSessionWebSocketTask?
    /// Tells a replaced socket's late callbacks from the live one's.
    private var generation = 0
    private var lastAudioAt = Date()
    private var lastPingAt = Date.distantPast
    private var pingOutstandingSince: Date?
    private var keepalive: DispatchSourceTimer?
    private var wakeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    /// The interface of the last working path, or nil before the first report.
    private var pathInterface: String?

    private var pendingAudio: TranslationAudioBuffer
    private var closingFrame: URLSessionWebSocketTask.Message?
    private var sendInFlight = false
    private var readyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    init(options: Options, label: String) {
        self.options = options
        pendingAudio = TranslationAudioBuffer(budget: options.replayBudgetBytes)
        self.label = label
        queue = DispatchQueue(label: "com.ikuyu.verelay.\(options.service.lowercased())")
        let configuration = URLSessionConfiguration.default
        configuration.networkServiceType = .responsiveData
        configuration.waitsForConnectivity = false
        let callbacks = OperationQueue()
        callbacks.maxConcurrentOperationCount = 1
        urlSession = URLSession(configuration: configuration, delegate: nil, delegateQueue: callbacks)
    }

    deinit {
        keepalive?.cancel()
        pathMonitor?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        urlSession.invalidateAndCancel()
    }

    // MARK: - lifecycle, from any thread

    var isFailed: Bool { failed.withLock { $0 } }

    func connect() {
        queue.async { [self] in
            guard task == nil, !isRetired else { return }
            lastAudioAt = Date()
            open()
            guard !isRetired else { return }
            startKeepalive()
            watchNetwork()
        }
    }

    func waitUntilReady(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if isRetired || isClosing || (isFailed && !isReconnecting) {
                    continuation.resume(returning: false)
                } else if isStarted {
                    continuation.resume(returning: true)
                } else {
                    let id = UUID()
                    readyWaiters[id] = continuation
                    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                        self?.readyWaiters.removeValue(forKey: id)?.resume(returning: false)
                    }
                }
            }
        }
    }

    /// Drain queued audio before the closing frame. An explicit cancellation
    /// is silent; a timeout or disconnect cannot be mistaken for a clean end.
    func finish(_ frame: @escaping @Sendable (_ sessionID: String) -> URLSessionWebSocketTask.Message) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                queue.async { [self] in
                    guard !isRetired else { continuation.resume(); return }
                    finishWaiters.append(continuation)
                    guard !isClosing else { return }
                    guard isStarted, task != nil else {
                        fail("\(options.service): disconnected before finishing.")
                        return
                    }
                    isClosing = true
                    closingFrame = frame(sessionID)
                    pump()
                    queue.asyncAfter(deadline: .now() + options.finishTimeout) { [weak self] in
                        guard let self, !isRetired, isClosing else { return }
                        fail("\(options.service): timed out waiting for the final transcript.")
                    }
                }
            }
        } onCancel: {
            self.close()
        }
    }

    func close() {
        queue.async { [self] in retire() }
    }

    private func retire() {
        guard !isRetired else { return }
        isRetired = true
        isClosing = true
        isStarted = false
        failed.withLock { $0 = true }
        keepalive?.cancel()
        keepalive = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        closingFrame = nil
        pendingAudio.removeAll()
        resolveReady(false)
        let waiting = finishWaiters
        finishWaiters.removeAll()
        for waiter in waiting { waiter.resume() }
        urlSession.invalidateAndCancel()
    }

    // MARK: - for the client, on the queue

    /// The server accepted the session. The existing FIFO already puts all
    /// earlier audio first, even if a ready callback immediately adds more.
    func sessionStarted() {
        guard !isRetired, !isClosing, !isStarted else { return }
        isStarted = true
        everStarted = true
        reconnectAttempts = 0
        pump()
        resolveReady(true)
    }

    func sessionFinished(_ complete: () -> Void = {}) {
        guard !isRetired else { return }
        guard !isClosing || closingFrame == nil else {
            fail("\(options.service): session ended before all audio was sent.")
            return
        }
        // An earlier overflow must not prevent the retained tail reaching
        // the service. Report it after the closing acknowledgement.
        if isClosing, pendingAudio.discardedBytes > 0 {
            fail("\(options.service): some audio was dropped before it could be sent.")
            return
        }
        complete()
        if isClosing { retire() }
    }

    func send(audio: Data) {
        guard !isRetired, !isClosing, !audio.isEmpty else { return }
        lastAudioAt = Date()
        pendingAudio.append(audio)
        if isDormant {
            isDormant = false
            scheduleReconnect(reason: "audio resumed", immediately: true)
        }
        pump()
    }

    /// Ends the current socket and, unless retired, opens another.
    func drop(reason: String) {
        guard !isRetired, task != nil else { return }
        guard !isClosing else {
            fail("\(options.service): disconnected before the final transcript (\(reason)).")
            return
        }
        BridgeLog.socket.notice("[\(label)] \(options.service) socket dropped: \(reason)")
        delegate?.socketWillDrop()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isStarted = false
        failed.withLock { $0 = true }
        guard reconnectAttempts < Self.earlyRetryLimit else {
            fail(pendingAudio.setupFailure("\(options.service): could not start a session: \(reason)",
                                           label: label, sampleRate: options.sampleRate))
            return
        }
        scheduleReconnect(reason: reason)
    }

    /// Retires the session with a message the user sees.
    func fail(_ message: String) {
        guard !isRetired else { return }
        // The listener can synchronously inspect isFailed or immediately
        // deliver the terminal event on the main actor.
        failed.withLock { $0 = true }
        if isStarted { delegate?.socketWillDrop() }
        BridgeLog.socket.error("[\(label)] \(message)")
        delegate?.socketFailed(message)
        retire()
    }

    // MARK: - opening

    private func open() {
        guard let request = delegate?.socketRequest() else {
            fail("\(options.service): the base URL is not valid")
            return
        }
        let task = urlSession.webSocketTask(with: request)
        self.task = task
        generation &+= 1
        sessionID = UUID().uuidString
        isStarted = false
        isDormant = false
        pingOutstandingSince = nil
        lastPingAt = Date()
        sendInFlight = false
        failed.withLock { $0 = false }
        BridgeLog.socket.notice("[\(label)] connecting to \(options.service)")
        task.resume()
        let opened = generation
        receive(from: task, generation: opened)
        if let frame = delegate?.socketOpeningFrame(sessionID: sessionID) {
            send(frame, on: task)
        }
        queue.asyncAfter(deadline: .now() + options.handshakeTimeout) { [weak self] in
            guard let self, generation == opened, self.task != nil, !isStarted, !isRetired else { return }
            // Initial startup should fail visibly instead of silently dropping
            // speech. A previously healthy call gets bounded recovery attempts.
            if everStarted && reconnectAttempts < Self.earlyRetryLimit {
                drop(reason: "session setup timed out")
            } else {
                fail(pendingAudio.setupFailure("\(options.service): timed out waiting for session setup.",
                                               label: label, sampleRate: options.sampleRate))
            }
        }
    }

    private func scheduleReconnect(reason: String, immediately: Bool = false) {
        guard !isRetired, !isReconnecting else { return }
        if !immediately, everStarted, pendingAudio.bytes == 0,
           Date().timeIntervalSince(lastAudioAt) >= options.dormantAfter {
            // Reopened by the next audio: an idle session is still billed.
            isDormant = true
            reconnectAttempts = 0
            BridgeLog.socket.notice("[\(label)] no audio; leaving the socket closed until speech resumes")
            return
        }
        isReconnecting = true
        reconnectAttempts += 1
        let delay = immediately ? 0 : min(
            Self.maximumReconnectDelay, pow(2, Double(reconnectAttempts - 1)) * 0.25
        )
        BridgeLog.socket.notice("[\(label)] reconnecting in \(delay) s (attempt \(reconnectAttempts)): \(reason)")
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            isReconnecting = false
            guard !isRetired, task == nil else { return }
            open()
        }
    }

    private func resolveReady(_ ready: Bool) {
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: ready) }
    }

    // MARK: - keeping alive

    private func startKeepalive() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pingInterval, repeating: Self.pingInterval,
                       leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.ping() }
        keepalive = timer
        timer.resume()
    }

    /// Pings the live socket and reopens one that stopped answering.
    private func ping() {
        guard !isRetired, !isClosing, let task else { return }
        let now = Date()
        if let since = pingOutstandingSince {
            if now.timeIntervalSince(since) >= Self.pongTimeout { drop(reason: "no pong") }
            return
        }
        // The timer's leeway can bring a tick slightly early.
        guard now.timeIntervalSince(lastPingAt) >= Self.pingInterval - 1 else { return }
        lastPingAt = now
        pingOutstandingSince = now
        let pinged = generation
        task.sendPing { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self, pinged == self.generation else { return }
                if let error {
                    self.drop(reason: "ping failed: \(error.localizedDescription)")
                } else {
                    self.pingOutstandingSince = nil
                }
            }
        }
    }

    /// Reopens at once when the Mac wakes or changes networks, rather than
    /// after a ping times out on an interface that no longer exists.
    private func watchNetwork() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in self?.drop(reason: "system woke from sleep") }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            // Offline is left to the ping. Only the primary interface counts:
            // AirDrop's and VPNs' come and go without the route changing.
            guard let self, path.status == .satisfied,
                  let interface = path.availableInterfaces.first?.name else { return }
            let previous = pathInterface
            pathInterface = interface
            guard let previous, previous != interface else { return }
            drop(reason: "network changed (\(previous) → \(interface))")
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    // MARK: - sending

    /// The setup frame is sent first. Each completion releases one more
    /// frame, then the closing frame after all accepted PCM.
    private func pump() {
        guard isStarted, !sendInFlight, let task, let delegate else { return }
        if let audio = pendingAudio.popFirst() {
            send(delegate.socketFrame(audio: audio, sessionID: sessionID), on: task)
        } else if let closingFrame {
            self.closingFrame = nil
            send(closingFrame, on: task)
        }
    }

    private func send(_ frame: URLSessionWebSocketTask.Message, on task: URLSessionWebSocketTask) {
        sendInFlight = true
        let sent = generation
        task.send(frame) { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self, sent == generation, self.task === task else { return }
                guard let error else {
                    sendInFlight = false
                    pump()
                    return
                }
                // Leave the pump paused. Give the receive side a moment to
                // supply a more specific reason before reopening.
                queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard let self, sent == generation, self.task === task else { return }
                    drop(reason: "send failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - receiving

    private func receive(from task: URLSessionWebSocketTask, generation: Int) {
        task.receive { [weak self] result in
            self?.queue.async { [weak self] in
                guard let self, generation == self.generation, self.task === task else { return }
                switch result {
                case .success(let message):
                    self.delegate?.socketReceived(message)
                    if self.task === task { self.receive(from: task, generation: generation) }
                case .failure(let error):
                    self.receiveFailed(error, on: task)
                }
            }
        }
    }

    private func receiveFailed(_ error: any Error, on task: URLSessionWebSocketTask) {
        // A refused handshake: retrying the same key cannot help.
        if !isStarted, let status = (task.response as? HTTPURLResponse)?.statusCode,
           (400..<500).contains(status), status != 408, status != 429 {
            fail("\(options.service) refused the connection (HTTP \(status)). \(options.refusalAdvice)")
            return
        }
        drop(reason: "receive failed: \(error.localizedDescription)")
    }

    #if DEBUG
    func markStartedForTesting() {
        queue.sync { everStarted = true; isStarted = true }
    }
    #endif
}
