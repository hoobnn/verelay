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
    private static let dormantAfter: TimeInterval = 10
    /// Attempts at a first session. After one has worked, a drop is an
    /// incident and is retried for as long as there is audio.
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

    private var heldAudio: [Data] = []
    private var heldBytes = 0
    private var outbound: [(message: URLSessionWebSocketTask.Message, audioBytes: Int)] = []
    private var sendInFlight = false

    private var readyWaiters: [CheckedContinuation<Bool, Never>] = []
    private var finishWaiter: CheckedContinuation<Void, Never>?

    init(options: Options, label: String) {
        self.options = options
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
                if isRetired || (isFailed && !isReconnecting) {
                    continuation.resume(returning: false)
                } else if isStarted {
                    continuation.resume(returning: true)
                } else {
                    readyWaiters.append(continuation)
                    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                        self?.resolveReady(false)
                    }
                }
            }
        }
    }

    /// Sends the closing frame and waits for `sessionFinished()`, then closes.
    func finish(_ frame: @escaping @Sendable (_ sessionID: String) -> URLSessionWebSocketTask.Message) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                guard isStarted, task != nil, !isClosing else { continuation.resume(); return }
                isClosing = true
                finishWaiter = continuation
                enqueue(frame(sessionID), audioBytes: 0)
                queue.asyncAfter(deadline: .now() + options.finishTimeout) { [weak self] in
                    self?.sessionFinished()
                }
            }
        }
        close()
    }

    func close() {
        queue.async { [self] in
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
            outbound.removeAll()
            heldAudio.removeAll()
            heldBytes = 0
            resolveReady(false)
            sessionFinished()
            urlSession.invalidateAndCancel()
        }
    }

    // MARK: - for the client, on the queue

    /// The service accepted the session: audio may flow, held audio first.
    func sessionStarted() {
        isStarted = true
        everStarted = true
        reconnectAttempts = 0
        resolveReady(true)
        let carried = heldAudio
        heldAudio.removeAll()
        heldBytes = 0
        for chunk in carried { sendFrame(chunk) }
    }

    /// The service has flushed a session `finish` asked it to end.
    func sessionFinished() {
        finishWaiter?.resume()
        finishWaiter = nil
    }

    func send(audio: Data) {
        guard !isRetired, !isClosing, !audio.isEmpty else { return }
        lastAudioAt = Date()
        guard isStarted, task != nil else {
            heldAudio.append(audio)
            heldBytes += audio.count
            while heldBytes > options.replayBudgetBytes, !heldAudio.isEmpty {
                heldBytes -= heldAudio.removeFirst().count
            }
            if isDormant {
                isDormant = false
                scheduleReconnect(reason: "audio resumed", immediately: true)
            }
            return
        }
        sendFrame(audio)
    }

    /// Ends the current socket and, unless retired, opens another.
    func drop(reason: String) {
        guard !isRetired, !isClosing, task != nil else { return }
        BridgeLog.socket.notice("[\(label)] \(options.service) socket dropped: \(reason)")
        delegate?.socketWillDrop()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isStarted = false
        failed.withLock { $0 = true }
        guard everStarted || reconnectAttempts < Self.earlyRetryLimit else {
            fail("\(options.service): could not start a session: \(reason)")
            return
        }
        scheduleReconnect(reason: reason)
    }

    /// Retires the session with a message the user sees.
    func fail(_ message: String) {
        BridgeLog.socket.error("[\(label)] \(message)")
        delegate?.socketFailed(message)
        close()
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
        outbound.removeAll()
        sendInFlight = false
        failed.withLock { $0 = false }
        BridgeLog.socket.notice("[\(label)] connecting to \(options.service)")
        task.resume()
        receive(from: task, generation: generation)
        if let frame = delegate?.socketOpeningFrame(sessionID: sessionID) {
            enqueue(frame, audioBytes: 0)
        }
    }

    private func scheduleReconnect(reason: String, immediately: Bool = false) {
        guard !isRetired, !isReconnecting else { return }
        if !immediately, everStarted, Date().timeIntervalSince(lastAudioAt) >= Self.dormantAfter {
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
        let waiters = readyWaiters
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
            self?.queue.async {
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
            self?.queue.async { self?.drop(reason: "system woke from sleep") }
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
            reconnectAttempts = 0
            drop(reason: "network changed (\(previous) → \(interface))")
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    // MARK: - sending

    private func sendFrame(_ audio: Data) {
        // Oldest audio goes first on a backlog: it is the part nobody is
        // waiting for any more.
        var queued = outbound.reduce(0) { $0 + $1.audioBytes }
        while queued + audio.count > options.replayBudgetBytes,
              let stale = outbound.firstIndex(where: { $0.audioBytes > 0 }) {
            queued -= outbound.remove(at: stale).audioBytes
        }
        guard let frame = delegate?.socketFrame(audio: audio, sessionID: sessionID) else { return }
        enqueue(frame, audioBytes: audio.count)
    }

    private func enqueue(_ message: URLSessionWebSocketTask.Message, audioBytes: Int) {
        outbound.append((message, audioBytes))
        pump()
    }

    /// One send in flight, so order holds and a stall stays bounded.
    private func pump() {
        guard !sendInFlight, !outbound.isEmpty, let task else { return }
        let next = outbound.removeFirst()
        sendInFlight = true
        let sent = generation
        task.send(next.message) { [weak self] error in
            self?.queue.async {
                guard let self, sent == self.generation else { return }
                self.sendInFlight = false
                guard let error, !self.isClosing else { self.pump(); return }
                // The receive side knows why; give it the first word.
                self.queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard let self, sent == self.generation else { return }
                    self.drop(reason: "send failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - receiving

    private func receive(from task: URLSessionWebSocketTask, generation: Int) {
        task.receive { [weak self] result in
            self?.queue.async {
                guard let self, generation == self.generation, self.task === task || self.isClosing else { return }
                switch result {
                case .success(let message):
                    self.delegate?.socketReceived(message)
                    self.receive(from: task, generation: generation)
                case .failure(let error):
                    self.receiveFailed(error, on: task)
                }
            }
        }
    }

    private func receiveFailed(_ error: any Error, on task: URLSessionWebSocketTask) {
        if isClosing {
            failed.withLock { $0 = true }
            sessionFinished()
            return
        }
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
