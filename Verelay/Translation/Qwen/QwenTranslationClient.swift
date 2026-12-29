import AppKit
import Foundation
import Network

/// Streams 16 kHz PCM to Alibaba Model Studio's live translation model and
/// reports transcript and translation as they arrive.
///
/// Protocol: qwen3.8 for both preset and cloned voices; voice settings never
/// change the model or silently fall back to an older protocol.
/// https://help.aliyun.com/zh/model-studio/qwen3-8-livetranslate-flash-realtime
///
/// One client handles one direction. A call needs two: the far end translated
/// into the user's language, and the user translated into the far end's.
nonisolated final class QwenTranslationClient: NSObject, @unchecked Sendable {
    struct Config: Sendable {
        var apiKey: String
        var workspaceID: String
        var region: Region
        /// Language to translate into, e.g. "zh", "en". See the model's
        /// supported-language table.
        ///
        /// nil omits the translation configuration. Callers may display only
        /// ASR, but omission does not disable the service's default translation.
        var targetLanguage: String?
        /// qwen3.5 source language; qwen3.8 always detects it automatically.
        var sourceLanguage: String?
        /// Synthesised speech of the translation. Off by default: playing it
        /// during a call feeds back into the microphone.
        var wantsAudio: Bool
        /// Term overrides, source term to preferred translation.
        var phrases: [String: String]
        /// Whose voice the synthesised translation speaks in. Only has an
        /// effect when `wantsAudio` is on, since it is the audio it shapes.
        var voice: TranslationVoice
        enum Region: String, Sendable {
            case beijing = "cn-beijing"
            case singapore = "ap-southeast-1"
        }

        init(
            apiKey: String,
            workspaceID: String,
            region: Region = .beijing,
            targetLanguage: String?,
            sourceLanguage: String? = nil,
            wantsAudio: Bool = false,
            phrases: [String: String] = [:],
            voice: TranslationVoice = .preset
        ) {
            self.apiKey = apiKey
            self.workspaceID = workspaceID
            self.region = region
            self.targetLanguage = targetLanguage
            self.sourceLanguage = sourceLanguage
            self.wantsAudio = wantsAudio
            self.phrases = phrases
            self.voice = voice
        }

        var modelID: String { QwenTranslationClient.model }

        var sessionUpdate: [String: Any] {
            var translation: [String: Any]?
            if let targetLanguage {
                translation = ["language": targetLanguage]
                if !phrases.isEmpty {
                    translation?["corpus"] = ["phrases": phrases]
                }
            }

            var session: [String: Any] = [
                "output_modalities": wantsAudio ? ["text", "audio"] : ["text"],
                "audio": ["input": ["turn_detection": [
                    "type": "speaker_detection", "threshold": 0.5,
                ]]],
            ]
            if let translation { session["translation"] = translation }
            if wantsAudio, let frequency = voice.frequency, let name = voice.name {
                session["voice"] = name
                var audio = session["audio"] as? [String: Any] ?? [:]
                audio["output"] = ["voice": name]
                session["audio"] = audio
                session["enable_voice_clone"] = true
                session["voice_clone_options"] = ["frequency": frequency]
            }
            // qwen3.8 ASR is always enabled and detects the source language.
            // Do not send legacy input_audio_transcription / turn_detection.
            return session
        }

        var url: URL? {
            let trimmed = workspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
            // DNS label limit (RFC 1123): interpolated into `<workspaceID>.<region>.maas.aliyuncs.com`.
            guard (1...63).contains(trimmed.count),
                  trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                  !trimmed.hasPrefix("-"), !trimmed.hasSuffix("-") else { return nil }
            var components = URLComponents()
            components.scheme = "wss"
            components.host = "\(trimmed).\(region.rawValue).maas.aliyuncs.com"
            components.path = "/api-ws/v1/realtime"
            components.queryItems = [
                URLQueryItem(name: "model", value: modelID)
            ]
            return components.url
        }
    }

    static let model = "qwen3.8-livetranslate-flash-realtime"

    /// Read once: `ProcessInfo.environment` builds a fresh dictionary on
    /// every access, and this is checked for every inbound frame.
    private static let tracesFrames =
        ProcessInfo.processInfo.environment["CALLAUDIO_DEBUG"] != nil

    /// Mutable only so a session can fall back to the stock voice when the
    /// service rejects the cloned one; see `handleServiceError`. Every other
    /// field is fixed for the client's lifetime.
    private let diagnosticLabel: String
    private var itemLinks = ServerItemLinks()
    private var streamID = UUID().uuidString
    private var receivedEventIDs = Set<String>()
    private var eventIDOrder: [String] = []
    private var finalTranslationByItem: [String: String] = [:]
    private var finalItemOrder: [String] = []
    private var config: Config
    private var task: URLSessionWebSocketTask?
    /// One session for every socket this client opens. A reopen only needs a
    /// new task; a new session per socket leaked the old one (and its
    /// delegate queue) on every reconnect, since nothing invalidated it, and
    /// gave up TLS session resumption on the handshake that most needs it.
    private let urlSession: URLSession
    private let lock = NSLock()
    private var isOpen = false
    private var sawSessionUpdated = false
    private var pendingAudio: [Data] = []
    private var pendingAudioBytes = 0
    private var finishContinuations: [CheckedContinuation<Void, Never>] = []
    private var readyContinuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var isDead = false
    /// Set once teardown starts. The socket errors out on the parked
    /// `receive` as soon as it is cancelled, which is expected rather than a
    /// failure worth reporting.
    private var isClosing = false

    // MARK: - reconnection

    /// True once `close()` was called, so nothing reopens the socket behind
    /// the caller's back. `isDead` cannot serve this: a socket that dropped on
    /// its own is dead too, and that is precisely the case worth reopening.
    private var isRetired = false

    /// How many times the socket has been reopened without a working session
    /// in between. Reset the moment `session.updated` lands, so a call that
    /// drops once an hour never walks up the backoff ladder.
    private var reconnectAttempts = 0

    /// Which socket a callback belongs to.
    ///
    /// Cancelling a replaced socket makes its parked `receive` fail, and that
    /// failure arrives *after* the new socket is already installed. Without a
    /// generation to check against, the old socket's dying breath would be
    /// read as the new one failing and tear it straight back down — an
    /// endless reconnect loop that only shows up once a reconnect happens.
    private var generation = 0

    /// Set while a reopen is scheduled or in flight, so a burst of failures —
    /// the parked `receive` and an in-flight `send` both error on the same
    /// drop — reopens once rather than racing two sockets onto one stream.
    private var isReconnecting = false

    /// When the socket last heard from the service. A silent call still
    /// produces frames, so a gap here means the connection is gone rather
    /// than that nobody is talking.
    private var lastInboundAt = Date()

    /// Audio handed over while the socket was down, replayed once the new one
    /// is configured. Two seconds cover a reopen — measured at about 0.3 s
    /// from `resume()` to `session.updated`, plus the first 0.25 s backoff —
    /// with room for a slow network and for the silence gate's pre-roll,
    /// without letting a long outage push stale speech into the call.
    private var reconnectBuffer: [Data] = []
    private var reconnectBufferedBytes = 0

    /// Reopen after this long without a single inbound frame. The service
    /// closes an idle session on its own, and the drop is not always reported
    /// as a socket error — see `sweepIfStalled()`.
    ///
    /// Held well above the service's own quiet stretch. It routinely goes
    /// 20-25 seconds without a frame on a live call and then resumes on its
    /// own, so a shorter window spends the call reconnecting through healthy
    /// silence — and every reopen costs a handshake, drops most of a second
    /// of queued speech, and invalidates the server-side voice clone.
    private static let inboundTimeout: TimeInterval = 40

    /// How often the idle check runs. Well under `inboundTimeout` so the
    /// detection latency is bounded by the timeout rather than by the tick.
    private static let sweepInterval: TimeInterval = 5

    /// Ceiling on the backoff, so a service outage retries forever at a
    /// sane rate rather than either hammering it or giving up on the call.
    private static let maximumReconnectDelay: TimeInterval = 8

    /// At 16 kHz mono Int16 one second is 32000 bytes. Bounds the replay
    /// buffer by duration rather than by chunk count, which varies with the
    /// capture device's buffer size.
    private static let reconnectBufferBytes = 64_000

    /// How often a WebSocket ping is sent. The service answers pongs (58 ms
    /// measured), and unlike inbound events they do not depend on anyone
    /// speaking, so they detect a dead connection long before the 40 s
    /// inbound timeout that has to sit above the service's own quiet spells.
    private static let pingInterval: TimeInterval = 5

    /// A ping still unanswered after this long means the connection is gone.
    /// Two ping intervals, so a single slow round trip on a congested link
    /// does not cost a reconnect.
    private static let pongTimeout: TimeInterval = 9

    /// With no audio handed over for this long, a dropped socket is left
    /// closed rather than reopened. Nothing is waiting on it — the silence
    /// gate has stopped the upload — so a reconnect ladder running through a
    /// quiet stretch or an outage would only spend handshakes. The next audio
    /// reopens it at once, and the reconnect buffer carries that audio
    /// across the handshake.
    private static let dormantAfter: TimeInterval = 10

    private var lastPingAt = Date.distantPast
    private var pingOutstandingSince: Date?
    private var lastAudioAt = Date()
    /// Set while the socket is deliberately left closed for want of audio.
    private var isDormant = false
    /// When the current reopen began, for the recovery-time log line.
    private var reconnectStartedAt: Date?
    private var pathMonitor: NWPathMonitor?
    /// The interfaces the last satisfied path ran over, or nil while offline.
    private var pathSignature: String??
    private var wakeObserver: NSObjectProtocol?

    /// WebSocketTask accepts concurrent sends, but unconstrained sends turn a
    /// brief network stall into hundreds of live completion handlers. A
    /// single pump preserves ordering and makes the in-flight bound explicit.
    private struct OutboundMessage: @unchecked Sendable {
        let text: String
        let task: URLSessionWebSocketTask
        let generation: Int
        /// PCM bytes this message carries, 0 for anything that is not audio.
        /// The encoded frame is a third larger and JSON-wrapped, so it cannot
        /// stand in for the duration the budget is really about.
        let audioBytes: Int

        var isAudio: Bool { audioBytes > 0 }
    }
    /// How much audio may sit queued behind a slow send before the oldest is
    /// dropped.
    ///
    /// Expressed in bytes rather than in messages because the caller chooses
    /// the chunk size: counting messages made the real tolerance a second of
    /// speech at 100 ms chunks and four tenths at 40 ms, so shortening the
    /// chunks to cut latency would have quietly shortened the network
    /// tolerance too. One second at 16 kHz mono Int16 is the same second
    /// either way.
    ///
    /// Matches the reconnect buffer, so the replay that follows a reopen is
    /// never trimmed by the pump it is replayed through.
    private static let outboundAudioBudget = reconnectBufferBytes
    private let outboundQueue = DispatchQueue(label: "call-audio-bridge.outbound")
    private var outboundMessages: [OutboundMessage] = []
    private var outboundHead = 0
    private var outboundInFlight = false

    private var sweepTimer: DispatchSourceTimer?
    private let sweepQueue = DispatchQueue(label: "call-audio-bridge.keepalive")

    var onEvent: (@Sendable (TranslationEvent) -> Void)?
    #if DEBUG
    /// Opt-in protocol trace for deterministic file replay; never enabled by UI.
    var onRawFrameForTesting: (@Sendable (String) -> Void)?
    var outboundSendForTesting: (@Sendable (String, @escaping @Sendable (Error?) -> Void) -> Void)?
    var beforeOutboundEnqueueForTesting: (@Sendable () -> Void)?
    #endif

    /// True once the socket has failed or been closed; callers should stop
    /// sending audio.
    var isFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return isDead
    }

    /// Waits for `session.updated`. Returns false if the connection failed
    /// first, so a caller can abort instead of streaming into a dead socket.
    func waitUntilReady(timeout: TimeInterval = 15) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            let unavailable = isDead || isClosing || isRetired
            if unavailable || sawSessionUpdated {
                lock.unlock()
                continuation.resume(returning: !unavailable)
                return
            }
            let id = UUID()
            readyContinuations[id] = continuation
            lock.unlock()

            // A shorter wait (or a timer left from the previous connection)
            // must not fail another caller's handshake.
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                let waiter = self.lock.withLock { self.readyContinuations.removeValue(forKey: id) }
                waiter?.resume(returning: false)
            }
        }
    }

    private func resumeReady(_ ready: Bool) {
        lock.lock()
        let waiting = readyContinuations.values
        readyContinuations.removeAll()
        lock.unlock()
        for continuation in waiting { continuation.resume(returning: ready) }
    }

    private var isClosingNow: Bool {
        lock.lock(); defer { lock.unlock() }
        return isClosing
    }

    /// The live configuration, read under the socket lifecycle lock.
    private var currentConfig: Config {
        lock.lock(); defer { lock.unlock() }
        return config
    }

    /// Marks the socket unusable, and — unless the caller retired it — asks
    /// for a new one.
    ///
    /// `reason` is nil for a deliberate teardown, where the death is the
    /// point and there is nothing to recover.
    private func markDead(reason: String? = nil) {
        lock.lock()
        let alreadyDead = isDead
        isDead = true
        let retired = isRetired
        lock.unlock()
        guard !alreadyDead else { return }
        resumeReady(false)
        resumeFinish()
        guard let reason, !retired else { return }
        // Close open translation audio state so queued AI replies can follow
        // after drain even if the socket stays dormant until next speech.
        onEvent?(.audioStreamEnded)
        scheduleReconnect(reason: reason)
    }

    init(config: Config, diagnosticLabel: String = "unspecified") {
        self.diagnosticLabel = diagnosticLabel
        self.config = config
        let callbackQueue = OperationQueue()
        callbackQueue.name = "call-audio-bridge.websocket"
        callbackQueue.maxConcurrentOperationCount = 1
        let configuration = URLSessionConfiguration.default
        // Interactive traffic: asks Wi-Fi for the low-latency access category
        // rather than best effort. A hint, not a guarantee.
        configuration.networkServiceType = .responsiveData
        // Fail fast so the reconnect ladder, not the session, owns retrying.
        configuration.waitsForConnectivity = false
        urlSession = URLSession(
            configuration: configuration, delegate: nil, delegateQueue: callbackQueue
        )
        super.init()
    }

    // MARK: - lifecycle

    func connect() {
        lock.lock()
        guard task == nil, !isRetired else { lock.unlock(); return }
        guard let url = config.url else {
            lock.unlock()
            BridgeLog.socket.error("[\(self.diagnosticLabel)] invalid workspace ID")
            onEvent?(.failed("Model Studio: the workspace ID is not valid"))
            close()
            return
        }
        lastAudioAt = Date()
        openLocked(url: url)
        lock.unlock()
        startSweepTimer()
        startNetworkWatch()
    }

    /// Builds and resumes the socket. The caller holds `lock`, because a
    /// reopen has to swap the task in the same critical section that cleared
    /// the old one — otherwise audio arriving in between sees `task == nil`
    /// and is dropped rather than queued.
    private func openLocked(url: URL) {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let task = urlSession.webSocketTask(with: request)
        self.task = task
        // A fresh socket starts from a clean slate in every respect that
        // decides whether audio flows: nothing is configured yet, nothing has
        // failed yet, and the idle clock starts now rather than carrying the
        // dead socket's last frame time into the new one.
        isOpen = false
        isDead = false
        isClosing = false
        sawSessionUpdated = false
        isDormant = false
        lastInboundAt = Date()
        lastPingAt = Date()
        pingOutstandingSince = nil
        generation &+= 1
        let opened = generation

        let host = url.host ?? "?"
        BridgeLog.socket.notice("connecting to \(host)")
        task.resume()
        // Both reach for `lock` themselves, so they run after the caller has
        // released it. Hopping off keeps `openLocked` free of a re-entrant
        // lock while still ordering them after the task is installed.
        sweepQueue.async { [weak self] in
            guard let self else { return }
            self.receiveNext(generation: opened)
            self.sendSessionUpdate()
        }
    }

    /// Whether `generation` is still the live socket. A callback from an
    /// older one is reporting a socket that has already been replaced.
    private func isCurrent(_ generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == self.generation
    }

    /// Reopens the socket after a drop, unless the caller has retired it.
    ///
    /// The service closes a session that has gone quiet, and a call has quiet
    /// stretches by nature — nobody speaks for a minute, the socket goes, and
    /// from the audio side nothing looks wrong: capture still runs, buffers
    /// still convert, and `sendAudio` still accepts them. The result is a
    /// session that has silently stopped subtitling while claiming to run.
    /// Reopening is what makes a pause in the conversation survivable.
    private func scheduleReconnect(reason: String, immediately: Bool = false) {
        lock.lock()
        guard !isRetired, !isClosing, !isReconnecting else { lock.unlock(); return }
        // Nothing has been handed over for a while: the upload is gated off,
        // so a new socket would sit idle until the service closes it again.
        // Stay closed and let the next audio reopen it.
        if !immediately, Date().timeIntervalSince(lastAudioAt) >= Self.dormantAfter {
            let stale = task
            task = nil
            isDead = true
            isOpen = false
            sawSessionUpdated = false
            let wasDormant = isDormant
            isDormant = true
            reconnectAttempts = 0
            reconnectStartedAt = nil
            generation &+= 1
            lock.unlock()
            stale?.cancel(with: .goingAway, reason: nil)
            if !wasDormant {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] no audio for \(Int(Self.dormantAfter))s; "
                        + "leaving the socket closed until speech resumes (\(reason))"
                )
            }
            return
        }
        isReconnecting = true
        isDormant = false
        reconnectAttempts += 1
        let attempt = reconnectAttempts
        if reconnectStartedAt == nil { reconnectStartedAt = Date() }
        lock.unlock()

        // Exponential, capped: the first retry is immediate enough to be
        // invisible in conversation, and a service that is genuinely down is
        // not hammered. Waking from dormancy skips the wait: speech is
        // already queueing behind the handshake.
        let delay = immediately ? 0 : min(
            Self.maximumReconnectDelay,
            pow(2, Double(attempt - 1)) * 0.25
        )
        BridgeLog.socket.notice(
            "reconnecting in \(String(format: "%.2f", delay))s (attempt \(attempt)): \(reason)"
        )

        sweepQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard !self.isRetired, let url = self.config.url else {
                self.isReconnecting = false
                self.lock.unlock()
                return
            }
            // Drop the old socket before opening the new one: its parked
            // `receive` would otherwise keep a second stream alive.
            let stale = self.task
            self.task = nil
            self.openLocked(url: url)
            self.isReconnecting = false
            self.lock.unlock()
            stale?.cancel(with: .goingAway, reason: nil)
        }
    }

    /// Reopens a socket that has gone quiet without erroring.
    ///
    /// A dropped connection does not always surface as a `receive` failure:
    /// the service can stop answering while the socket stays nominally open,
    /// and the parked `receive` then waits forever. Inbound frames are the
    /// only reliable liveness signal, because the service emits them
    /// throughout a session rather than only when someone speaks.
    private func sweepIfStalled() {
        lock.lock()
        let idle = Date().timeIntervalSince(lastInboundAt)
        // A socket that is gone or dead is the case most in need of the
        // sweep, not the case to skip: the paths that end a socket without
        // reopening — a service error, a second failure arriving after
        // `markDead` already ran, a reconnect refused mid-flight — leave a
        // session that captures audio, converts it, and streams it nowhere.
        // Requiring a live task here is what let a dead lane stay dead for a
        // whole call while every other signal looked healthy.
        let stranded = task == nil || isDead
        // `isClosing` covers the `finish()` window, where the caller is
        // winding the session down but has not retired it yet. Reopening
        // there would race a new socket against the drain.
        let active = !isRetired && !isClosing && !isReconnecting && !isDormant
        // Inbound silence only means something while audio is going out: with
        // the upload gated off the service has nothing to answer, and a
        // measured two-minute gap left the session healthy — it answered
        // every ping and translated the next audio sent. The ping below
        // covers liveness in that stretch.
        let expectsInbound = Date().timeIntervalSince(lastAudioAt) < Self.dormantAfter
        let shouldSweep = active
            && (stranded || (expectsInbound && idle >= Self.inboundTimeout))
        // A ping unanswered past the timeout is a connection that died
        // without saying so — Wi-Fi handoff, sleep, a NAT that forgot us.
        let now = Date()
        let pongOverdue = active && !stranded
            && pingOutstandingSince.map { now.timeIntervalSince($0) >= Self.pongTimeout } == true
        let pingTask = active && !stranded && pingOutstandingSince == nil
            && now.timeIntervalSince(lastPingAt) >= Self.pingInterval ? task : nil
        let pingGeneration = generation
        if pingTask != nil {
            lastPingAt = now
            pingOutstandingSince = now
        }
        lock.unlock()
        if shouldSweep {
            scheduleReconnect(
                reason: stranded
                    ? "socket went away without reopening"
                    : "no inbound frame for \(Int(idle))s"
            )
            return
        }
        if pongOverdue {
            BridgeLog.socket.error(
                "[\(self.diagnosticLabel)] no pong for \(Int(Self.pongTimeout))s"
            )
            markDead(reason: "no pong for \(Int(Self.pongTimeout))s")
            return
        }
        pingTask?.sendPing { [weak self] error in
            guard let self, self.isCurrent(pingGeneration) else { return }
            if let error {
                guard !self.isClosingNow else { return }
                self.markDead(reason: "ping failed: \(error.localizedDescription)")
                return
            }
            self.lock.lock()
            self.pingOutstandingSince = nil
            self.lock.unlock()
        }
    }

    /// Reopens at once when the route to the service changes or the Mac
    /// wakes, rather than waiting for a ping to time out on a socket bound to
    /// an interface that no longer exists.
    private func startNetworkWatch() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // Only the primary interface: the full list also carries awdl0
            // (AirDrop, Handoff) and utun* (VPN, Private Relay), which come
            // and go without the route to the service changing.
            let signature: String? = path.status == .satisfied
                ? path.availableInterfaces.first?.name ?? "unknown"
                : nil
            self.lock.lock()
            let previous = self.pathSignature
            self.pathSignature = signature
            self.lock.unlock()
            // The first report is the path we connected over; offline is
            // left to the ping, which will fail on its own.
            guard let previous, let signature, previous != signature else { return }
            self.reopen(reason: "network path changed (\(previous ?? "offline") → \(signature))")
        }
        let wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.sweepQueue.async { self?.reopen(reason: "system woke from sleep") }
        }
        lock.lock()
        guard !isRetired, pathMonitor == nil else {
            lock.unlock()
            NSWorkspace.shared.notificationCenter.removeObserver(wake)
            return
        }
        pathMonitor = monitor
        wakeObserver = wake
        lock.unlock()
        monitor.start(queue: sweepQueue)
    }

    /// A reopen for a known cause rather than a failure: the backoff starts
    /// over, and a dormant socket stays dormant.
    private func reopen(reason: String) {
        lock.lock()
        let skip = isRetired || isClosing || isDormant || task == nil
        if !skip { reconnectAttempts = 0 }
        lock.unlock()
        guard !skip else { return }
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] reopening: \(reason)"
        )
        markDead(reason: reason)
    }

    /// Decides what a service `error` frame means for the session.
    ///
    /// The service reports fatal and transient conditions through the same
    /// event, and the socket is closed underneath either way. Reporting every
    /// one as `.failed` retires the whole session at the UI, which is how a
    /// single recoverable 400 used to end subtitling for the rest of a call
    /// while audio capture carried on feeding a socket nobody would reopen.
    private func handleServiceError(_ message: String) {
        // A missing cloned voice must be visible. Never silently change the
        // requested voice or switch model to make an unsuccessful clone look OK.
        if currentConfig.wantsAudio, currentConfig.voice.frequency != nil,
           isMissingClonedVoice(message) {
            onEvent?(.failed(message))
            close()
            return
        }

        guard isRecoverable(message) else {
            // Retire it: a bad key or an unreachable model is not going to
            // resolve itself, and the idle sweep would otherwise keep
            // reopening the socket to collect the same rejection forever.
            onEvent?(.failed(message))
            close()
            return
        }

        BridgeLog.socket.notice(
            "service error is recoverable; reopening rather than failing the session"
        )
        markDead(reason: "service error: \(message)")
    }

    /// Whether the service is rejecting a cloned voice it can no longer find.
    private func isMissingClonedVoice(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("voice")
            && (lowered.contains("could not be found")
                || lowered.contains("not found"))
    }

    /// Whether reopening the socket stands a chance of clearing the error.
    ///
    /// Deliberately a denylist of the conditions a reconnect cannot fix —
    /// bad credentials, a model the account cannot reach, exhausted quota.
    /// Anything else is treated as transient, because the cost of retrying a
    /// genuinely fatal error is a bounded backoff loop, while the cost of
    /// giving up on a transient one is the rest of the call.
    private func isRecoverable(_ message: String) -> Bool {
        let lowered = message.lowercased()
        let fatal = [
            "invalidapikey", "invalid api key", "unauthorized", "forbidden",
            "authenticationerror", "accessdenied", "permissiondenied",
            "model not found", "modelnotfound", "invalidaccesskeyid",
            "arrearage", "quota", "insufficient",
        ]
        return !fatal.contains { lowered.contains($0) }
    }

    private func startSweepTimer() {
        lock.lock()
        guard sweepTimer == nil, !isRetired else { lock.unlock(); return }
        let timer = DispatchSource.makeTimerSource(queue: sweepQueue)
        timer.schedule(
            deadline: .now() + Self.sweepInterval,
            repeating: Self.sweepInterval,
            leeway: .milliseconds(500)
        )
        timer.setEventHandler { [weak self] in self?.sweepIfStalled() }
        sweepTimer = timer
        lock.unlock()
        timer.resume()
    }

    /// Records that the service is still talking to us. Called for every
    /// inbound frame, including the routine ones the parser ignores.
    private func noteInbound() {
        lock.lock()
        lastInboundAt = Date()
        lock.unlock()
    }

    /// Sends `session.finish` and waits for `session.finished` before closing.
    /// The service drops the last utterance if the socket closes without it.
    func finish() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Register before sending: even an immediate acknowledgement or
            // concurrent close must wake every caller, with just one finish.
            lock.lock()
            guard task != nil, isOpen, !isDead, !isRetired,
                  !isClosing || !finishContinuations.isEmpty else {
                lock.unlock()
                continuation.resume()
                return
            }
            let shouldSend = !isClosing
            isClosing = true
            finishContinuations.append(continuation)
            lock.unlock()
            guard shouldSend else { return }
            send(["type": "session.finish"])

            // The server normally answers in well under a second; this bounds
            // a hang rather than setting an expected wait.
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.resumeFinish()
            }
        }
        close()
    }

    func close() {
        lock.lock()
        guard !isRetired else { lock.unlock(); return }
        let task = self.task
        let timer = sweepTimer
        let monitor = pathMonitor
        let wake = wakeObserver
        pathMonitor = nil
        wakeObserver = nil
        self.task = nil
        sweepTimer = nil
        isOpen = false
        isDead = true
        isClosing = true
        // Retiring is what distinguishes this from a dropped socket: the
        // caller is done, so nothing may reopen it. A reconnect already in
        // flight checks this flag before swapping a new task in.
        isRetired = true
        let closedGeneration = generation
        generation &+= 1
        sawSessionUpdated = false
        pendingAudio.removeAll()
        pendingAudioBytes = 0
        reconnectBuffer.removeAll()
        reconnectBufferedBytes = 0
        let readyWaiters = readyContinuations.values
        readyContinuations.removeAll()
        let finishWaiters = finishContinuations
        finishContinuations.removeAll()
        lock.unlock()
        for continuation in readyWaiters { continuation.resume(returning: false) }
        for continuation in finishWaiters { continuation.resume() }
        outboundQueue.async { [weak self] in
            guard let self else { return }
            let pending = self.outboundMessages.count - self.outboundHead
            if pending > 0 || self.outboundInFlight {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] closed generation=\(closedGeneration) dropping pending=\(pending) inFlight=\(self.outboundInFlight)"
                )
            }
            self.outboundMessages.removeAll()
            self.outboundHead = 0
        }
        timer?.cancel()
        monitor?.cancel()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        task?.cancel(with: .goingAway, reason: nil)
        urlSession.invalidateAndCancel()
    }

    private func resumeFinish() {
        lock.lock()
        let waiting = finishContinuations
        finishContinuations.removeAll()
        lock.unlock()
        for continuation in waiting { continuation.resume() }
    }

    // MARK: - sending

    private func sendSessionUpdate() {
        let config = currentConfig
        let sessionConfig = config.sessionUpdate
        let keys = sessionConfig.keys.sorted().joined(separator: ",")
        BridgeLog.socket.notice(
            "session.update \(config.modelID) sending keys: \(keys)"
        )
        // Named on its own line because it is the one setting whose effect
        // the user feels on every subtitle, and the one most worth checking
        // against what `session.updated` echoes back.
        BridgeLog.socket.notice(
            "segmentation requested: audio.input.turn_detection=speaker_detection threshold=0.5"
        )
        send(["type": "session.update", "session": sessionConfig])
    }

    /// Queues audio until the session is configured; the service rejects
    /// `input_audio_buffer.append` sent before `session.updated`.
    ///
    /// Audio that arrives between a drop and the reopened session is held in
    /// `reconnectBuffer` rather than discarded, so the sentence being spoken
    /// across the gap is still translated once the new socket is configured.
    func sendAudio(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        lock.lock()
        // No socket and not coming back: the client is retired, so this is
        // capture outliving the session by a buffer or two rather than a
        // fault worth reporting.
        guard !isRetired, !isClosing else { lock.unlock(); return }
        lastAudioAt = Date()

        // Dormant: the socket was left closed while nothing was sent. Hold
        // this audio like any reconnect gap and reopen without backoff.
        if isDormant {
            isDormant = false
            reconnectBuffer.append(pcm)
            reconnectBufferedBytes += pcm.count
            lock.unlock()
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] audio resumed; reopening dormant socket"
            )
            scheduleReconnect(reason: "audio resumed", immediately: true)
            return
        }

        // Mid-reconnect. Keep the most recent second and let the rest go:
        // what matters is not losing the words spoken across the gap, and
        // audio older than that arrives too late to be worth translating.
        guard task != nil, !isDead else {
            reconnectBuffer.append(pcm)
            reconnectBufferedBytes += pcm.count
            while reconnectBufferedBytes > Self.reconnectBufferBytes,
                  !reconnectBuffer.isEmpty {
                reconnectBufferedBytes -= reconnectBuffer.removeFirst().count
            }
            lock.unlock()
            return
        }

        if !sawSessionUpdated {
            // One second by bytes, not by device-dependent callback count.
            pendingAudio.append(pcm)
            pendingAudioBytes += pcm.count
            var dropped = false
            while pendingAudioBytes > Self.reconnectBufferBytes,
                  !pendingAudio.isEmpty {
                pendingAudioBytes -= pendingAudio.removeFirst().count
                dropped = true
            }
            let depth = pendingAudioBytes
            let shouldLog = dropped && noteQueueFullLocked()
            lock.unlock()
            // A handshake that never lands looks exactly like a working
            // capture from the audio side, so say it out loud — but once a
            // second, not once per buffer: at ten buffers a second the log
            // itself otherwise becomes the problem.
            if shouldLog {
                BridgeLog.socket.error(
                    "handshake audio queue capped at \(depth) bytes; discarding oldest audio"
                )
            }
            return
        }
        lock.unlock()
        appendAudio(pcm)
    }

    /// Whether the queue-full line is due again. Caller holds `lock`.
    private func noteQueueFullLocked() -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastQueueFullLog) >= 1 else { return false }
        lastQueueFullLog = now
        return true
    }

    private var lastQueueFullLog = Date.distantPast

    /// Built by hand: Base64 needs no JSON escaping, and this runs 25 times a
    /// second per direction, where a `JSONSerialization` round trip through a
    /// dictionary was most of the cost of each frame.
    private func appendAudio(_ pcm: Data) {
        enqueueOutbound(
            text: #"{"type":"input_audio_buffer.append","audio":""#
                + pcm.base64EncodedString() + #""}"#,
            audioBytes: pcm.count
        )
    }

    private func flushPendingAudio() {
        lock.lock()
        let queued = pendingAudio
        pendingAudio.removeAll()
        pendingAudioBytes = 0
        lock.unlock()
        for chunk in queued { appendAudio(chunk) }
    }

    private func send(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        enqueueOutbound(text: text, audioBytes: 0)
    }

    private func enqueueOutbound(text: String, audioBytes: Int) {
        lock.lock()
        let task = self.task
        let generation = self.generation
        lock.unlock()
        guard let task else { return }
        let message = OutboundMessage(
            text: text, task: task, generation: generation,
            audioBytes: audioBytes
        )
        #if DEBUG
        beforeOutboundEnqueueForTesting?()
        #endif
        outboundQueue.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            if audioBytes > 0 {
                var queued = self.outboundMessages[self.outboundHead...]
                    .reduce(0) { $0 + $1.audioBytes }
                // Drop from the front until the new chunk fits. Oldest first,
                // because on a backlog the stale audio is the part nobody is
                // waiting for any more.
                while queued + audioBytes > Self.outboundAudioBudget {
                    guard let stale = self.outboundMessages[self.outboundHead...]
                        .firstIndex(where: \.isAudio) else { break }
                    queued -= self.outboundMessages[stale].audioBytes
                    self.outboundMessages.remove(at: stale)
                }
            }
            self.outboundMessages.append(message)
            self.pumpOutbound()
        }
    }

    private func pumpOutbound() {
        guard !outboundInFlight else { return }
        while outboundHead < outboundMessages.count,
              !isCurrent(outboundMessages[outboundHead].generation) {
            outboundHead += 1
        }
        guard outboundHead < outboundMessages.count else {
            outboundMessages.removeAll(keepingCapacity: true)
            outboundHead = 0
            return
        }
        let message = outboundMessages[outboundHead]
        outboundHead += 1
        if outboundHead >= 64, outboundHead * 2 >= outboundMessages.count {
            outboundMessages.removeFirst(outboundHead)
            outboundHead = 0
        }
        outboundInFlight = true
        #if DEBUG
        if let sendForTesting = outboundSendForTesting {
            sendForTesting(message.text) { [weak self] error in
                self?.finishOutboundSend(error, generation: message.generation)
            }
            return
        }
        #endif
        message.task.send(.string(message.text)) { [weak self] error in
            self?.finishOutboundSend(error, generation: message.generation)
        }
    }

    private func finishOutboundSend(_ error: Error?, generation: Int) {
        outboundQueue.async { [weak self] in
            guard let self else { return }
            self.outboundInFlight = false
            if let error { self.handleSendFailure(error, generation: generation) }
            self.pumpOutbound()
        }
    }

    private func handleSendFailure(_ error: Error, generation: Int) {
            // As in `receiveNext`: a send that failed on a socket already
            // replaced is reporting the old connection's death, not the new
            // one's.
        guard isCurrent(generation) else { return }
        guard !isClosingNow else { markDead(); return }
        BridgeLog.socket.error(
            "send failed: \(error.localizedDescription)"
        )
        // Not reported as a session failure: the socket is about to be
        // reopened, and a red status for a drop the user never notices would
        // be worse than the drop.
        markDead(reason: "send failed: \(error.localizedDescription)")
    }

    // MARK: - receiving

    private func receiveNext(generation: Int) {
        lock.lock()
        let task = generation == self.generation ? self.task : nil
        lock.unlock()
        guard let task else { return }

        task.receive { [weak self] result in
            guard let self else { return }
            // A callback from a socket that has already been replaced says
            // nothing about the one now carrying the call. Cancelling the old
            // socket is what produced this, so treating it as a live failure
            // would tear down its healthy replacement.
            guard self.isCurrent(generation) else { return }
            switch result {
            case .failure(let error):
                guard !self.isClosingNow else { self.markDead(); return }
                BridgeLog.socket.error(
                    "receive failed: \(error.localizedDescription)"
                )
                self.markDead(reason: "receive failed: \(error.localizedDescription)")
            case .success(let message):
                // Any frame at all proves the connection is alive, including
                // the routine ones `handle` ignores.
                self.noteInbound()
                switch message {
                case .string(let text):
                    self.handle(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handle(text)
                    }
                @unknown default:
                    break
                }
                self.receiveNext(generation: generation)
            }
        }
    }

    /// The per-content final and response.done often repeat the same text
    /// with distinct event IDs. Keep fallback text and later corrections,
    /// and never collapse two different utterances just because they match.
    private func emitFinalTranslation(_ text: String, identity: TranslationEvent.Identity) {
        if let item = identity.itemID {
            guard finalTranslationByItem[item] != text else { return }
            if finalTranslationByItem.updateValue(text, forKey: item) == nil {
                finalItemOrder.append(item)
                if finalItemOrder.count > 256 {
                    finalTranslationByItem.removeValue(forKey: finalItemOrder.removeFirst())
                }
            }
        }
        let final = TranslationEvent.translationComplete(text)
        if identity.itemID != nil || identity.responseID != nil {
            onEvent?(.identified(identity, final))
        } else { onEvent?(final) }
    }

    private func handle(_ text: String) {
        #if DEBUG
        onRawFrameForTesting?(text)
        #endif
        if Self.tracesFrames {
            // stderr is invisible in a GUI app, so mirror it to the log where
            // a running session can actually be read.
            let frame = String(text.prefix(600))
            FileHandle.standardError.write(Data("<< \(frame)\n".utf8))
            BridgeLog.socket.notice("<< \(frame)")
        }
        guard let data = text.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let type = event["type"] as? String else { return }

        func delta() -> String { event["delta"] as? String ?? "" }
        func transcriptText() -> String {
            event["transcript"] as? String ?? event["text"] as? String ?? ""
        }

        if let id = event["event_id"] as? String {
            guard receivedEventIDs.insert(id).inserted else { return }
            eventIDOrder.append(id)
            if eventIDOrder.count > 4096 { receivedEventIDs.remove(eventIDOrder.removeFirst()) }
        }
        let identity = TranslationEvent.Identity(streamID: streamID,
            itemID: event["item_id"] as? String,
            responseID: event["response_id"] as? String,
            audioMS: (event["audio_start_ms"] ?? event["audio_end_ms"]) as? Int)
        func emit(_ value: TranslationEvent) {
            // Never discard server identity. Events missing IDs keep the legacy
            // path for compatibility; they are not guessed onto a known turn.
            if identity.itemID != nil || identity.responseID != nil {
                onEvent?(.identified(identity, value))
            } else { onEvent?(value) }
        }

        for link in itemLinks.observe(type: type, event: event) {
            onEvent?(.identified(.init(streamID: streamID, itemID: link.output),
                .itemLinked(output: link.output, source: link.source)))
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] verified segment link "
                    + "stream=\(self.streamID) output=\(link.output) source=\(link.source)"
            )
        }
        switch type {
        case "conversation.item.created", "response.output_item.added", "response.output_item.done":
            break // Metadata is classified above; role alone is insufficient.
        case "response.done":
            if let response = event["response"] as? [String: Any], let id = response["id"] as? String {
                let status = response["status"] as? String ?? "unknown"
                let outputs = response["output"] as? [[String: Any]] ?? []
                for item in outputs {
                    guard let itemID = item["id"] as? String else { continue }
                    let context = TranslationEvent.Identity(streamID: streamID, itemID: itemID, responseID: id)
                    for part in item["content"] as? [[String: Any]] ?? [] {
                        if let value = (part["transcript"] ?? part["text"]) as? String, !value.isEmpty {
                            emitFinalTranslation(value, identity: context)
                        }
                    }
                    onEvent?(.identified(context, .responseFinished(status)))
                }
                onEvent?(.identified(.init(streamID: streamID, responseID: id), .responseFinished(status)))
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] response ended "
                        + "stream=\(self.streamID) id=\(id) status=\(status)"
                )
            }
        case "response.created":
            if let response = event["response"] as? [String: Any], let id = response["id"] as? String {
                onEvent?(.identified(.init(streamID: streamID, responseID: id), .responseOpened))
            }
        case "response.content_part.added", "response.content_part.done",
             "input_audio_buffer.committed", "rate_limits.updated":
            // Named individually so the catch-all below stays meaningful:
            // these are routine and carry nothing the subtitles need.
            BridgeLog.socket.notice("server event: \(type)")

        case "session.created":
            itemLinks = ServerItemLinks()
            streamID = ((event["session"] as? [String: Any])?["id"] as? String) ?? UUID().uuidString
            receivedEventIDs.removeAll(); eventIDOrder.removeAll()
            finalTranslationByItem.removeAll()
            finalItemOrder.removeAll()
            if let id = event["event_id"] as? String {
                receivedEventIDs.insert(id); eventIDOrder.append(id)
            }
            onEvent?(.streamStarted(streamID))
            // Purely informational: the configuration that matters is the one
            // `session.update` sends back. Logged because its echo of the
            // server defaults is the reference for what we must not drop.
            let defaults = (event["session"] as? [String: Any])
                .map { $0.keys.sorted().joined(separator: ",") } ?? "?"
            BridgeLog.socket.notice(
                "session.created; server session keys: \(defaults)"
            )

        case "session.updated":
            if currentConfig.wantsAudio, let frequency = currentConfig.voice.frequency {
                let session = event["session"] as? [String: Any]
                let audio = session?["audio"] as? [String: Any]
                let output = audio?["output"] as? [String: Any]
                let options = session?["voice_clone_options"] as? [String: Any]
                guard session?["enable_voice_clone"] as? Bool == true,
                      options?["frequency"] as? String == frequency,
                      output?["voice"] as? String == currentConfig.voice.name else {
                    onEvent?(.failed("qwen3.8 did not confirm the requested voice-clone configuration"))
                    close()
                    return
                }
                BridgeLog.socket.notice("qwen3.8 voice clone configuration echoed; audio similarity still requires listening")
            }
            let acceptedSession = event["session"] as? [String: Any] ?? [:]
            let audio = acceptedSession["audio"] as? [String: Any]
            let input = audio?["input"] as? [String: Any]
            let accepted = input?["turn_detection"] as? [String: Any]
            let requestedType = "speaker_detection"
            if let accepted {
                let detectionType = accepted["type"] as? String ?? "unknown"
                let silence = (accepted["silence_duration_ms"] as? Int).map(String.init) ?? "not reported"
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] segmentation echoed: "
                        + "model=\(currentConfig.modelID) type=\(detectionType) silence_ms=\(silence)"
                )
                if detectionType != requestedType {
                    BridgeLog.socket.error("service segmentation type differs from request")
                }
            } else {
                BridgeLog.socket.error("service did not echo the model-specific segmentation configuration")
            }
            lock.lock()
            guard !isRetired, !isClosing, !isDead else { lock.unlock(); return }
            isOpen = true
            sawSessionUpdated = true
            // A working session clears the ladder, so the next drop — which
            // on a long call is a separate incident, not a continuation of
            // this one — retries promptly again.
            let wasReconnect = reconnectAttempts > 0
            reconnectAttempts = 0
            let recovery = reconnectStartedAt.map { Date().timeIntervalSince($0) }
            reconnectStartedAt = nil
            // Audio held across the gap goes in front of whatever queued
            // behind the handshake, so the utterance stays in order.
            let carried = reconnectBuffer
            reconnectBuffer.removeAll()
            reconnectBufferedBytes = 0
            pendingAudio.insert(contentsOf: carried, at: 0)
            pendingAudioBytes += carried.reduce(0) { $0 + $1.count }
            while pendingAudioBytes > Self.reconnectBufferBytes,
                  !pendingAudio.isEmpty {
                pendingAudioBytes -= pendingAudio.removeFirst().count
            }
            let queued = pendingAudio.count
            lock.unlock()
            BridgeLog.socket.notice(
                "session.updated; flushing \(queued) queued "
                    + "buffers\(wasReconnect ? " (after reconnect, \(carried.count) carried)" : "")"
            )
            if let recovery {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] recovered in \(String(format: "%.2f", recovery))s"
                )
            }
            emit(.sessionReady)
            resumeReady(true)
            flushPendingAudio()

        case "conversation.item.input_audio_transcription.delta":
            // q3.8's transcript path: a true delta, unlike the `.text`
            // snapshots the older models send.
            let value = delta()
            if !value.isEmpty { emit(.transcriptDelta(value)) }

        case "conversation.item.input_audio_transcription.text":
            // Confirmed text plus the still-changing tail; both are cumulative
            // snapshots, so they replace rather than append.
            let confirmed = event["text"] as? String ?? ""
            let stash = event["stash"] as? String ?? ""
            let value = confirmed + stash
            if !value.isEmpty { emit(.transcript(value)) }

        case "conversation.item.input_audio_transcription.completed":
            let value = transcriptText()
            emit(.transcriptComplete(value))

        case "conversation.item.input_audio_transcription.failed":
            emit(.failed("transcription failed: \(text)"))

        case "response.text.delta", "response.audio_transcript.delta":
            // True deltas, unlike the snapshot events below.
            let value = delta()
            if !value.isEmpty { emit(.translationDelta(value)) }

        case "response.text.text", "response.audio_transcript.text":
            let confirmed = event["text"] as? String ?? ""
            let stash = event["stash"] as? String ?? ""
            let value = confirmed + stash
            if !value.isEmpty { emit(.translation(value)) }

        case "response.text.done", "response.audio_transcript.done":
            let value = event["text"] as? String
                ?? event["transcript"] as? String ?? ""
            emitFinalTranslation(value, identity: identity)

        case "response.audio.delta":
            if let encoded = event["delta"] as? String,
               let audio = Data(base64Encoded: encoded) {
                emit(.audio(audio))
            }

        case "response.audio.done":
            emit(.audioComplete)

        case "input_audio_buffer.speech_started":
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] speech started stream=\(self.streamID) "
                    + "item=\(identity.itemID ?? "?") audio_ms=\(identity.audioMS ?? -1)"
            )
            emit(.speechStarted)

        case "input_audio_buffer.speech_stopped":
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] speech stopped stream=\(self.streamID) "
                    + "item=\(identity.itemID ?? "?") audio_ms=\(identity.audioMS ?? -1)"
            )
            emit(.speechStopped)

        case "session.finished":
            emit(.finished)
            resumeFinish()
            // Unsolicited, this is the service closing a session that went
            // quiet — the exact case where a pause in the conversation
            // otherwise ends the subtitles for good. Only a `finish()` we
            // asked for is the end of the stream; anything else reopens.
            if !isClosingNow {
                BridgeLog.socket.notice(
                    "service finished the session unprompted; reopening"
                )
                markDead(reason: "service closed an idle session")
            }

        case "error":
            let message = (event["error"] as? [String: Any])?["message"] as? String
                ?? text
            BridgeLog.socket.error("service error: \(message)")
            handleServiceError(message)

        default:
            // An event the parser does not know is indistinguishable from a
            // dead socket at the UI, so name it rather than dropping it.
            BridgeLog.socket.notice("unhandled event: \(type)")
        }
    }

    // MARK: - testing

    #if DEBUG
    func receiveFrameForTesting(_ frame: String) { handle(frame) }

    /// Drives the across-a-drop audio buffer without a socket.
    ///
    /// The reconnect itself needs a live service to exercise, but the part
    /// that decides whether a sentence spoken across the gap survives is
    /// plain state: what `sendAudio` does while the socket is down, and what
    /// `session.updated` replays afterwards. That part is worth pinning,
    /// because getting it wrong looks exactly like the bug reconnecting was
    /// added to fix — the call recovers, and the words spoken during the
    /// recovery are gone.
    func simulateDropForTesting() {
        lock.lock()
        task = nil
        isOpen = false
        isDead = true
        sawSessionUpdated = false
        lock.unlock()
    }

    /// The bytes currently held for replay.
    var bufferedBytesForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return reconnectBufferedBytes
    }

    /// The chunks currently held for replay, oldest first.
    var bufferedChunksForTesting: [Data] {
        lock.lock(); defer { lock.unlock() }
        return reconnectBuffer
    }

    /// Moves the held audio onto the pending queue the way a reopened
    /// session's `session.updated` does, and reports what is now queued.
    func drainBufferForTesting() -> [Data] {
        lock.lock()
        let carried = reconnectBuffer
        reconnectBuffer.removeAll()
        reconnectBufferedBytes = 0
        pendingAudio.insert(contentsOf: carried, at: 0)
        pendingAudioBytes += carried.reduce(0) { $0 + $1.count }
        let queued = pendingAudio
        lock.unlock()
        return queued
    }

    /// Retires the client the way `close()` does, without a socket to cancel.
    func retireForTesting() {
        lock.lock()
        isRetired = true
        lock.unlock()
    }

    /// Installs an open socket state without opening a network connection, for
    /// deterministic outbound queue tests.
    func installOpenSessionForTesting() {
        lock.lock()
        task = urlSession.webSocketTask(with: URL(string: "wss://example.invalid")!)
        isOpen = true
        isDead = false
        isClosing = false
        isRetired = false
        sawSessionUpdated = true
        generation &+= 1
        lock.unlock()
    }

    func outboundStateForTesting() -> (pending: Int, inFlight: Bool) {
        outboundQueue.sync {
            (outboundMessages.count - outboundHead, outboundInFlight)
        }
    }

    /// The cap the replay buffer is trimmed to, so a test can state its
    /// expectation in terms of the same budget rather than a copied literal.
    static var reconnectBufferBytesForTesting: Int { reconnectBufferBytes }
    #endif
}

/// How the service is asked for each voice.
nonisolated extension TranslationVoice {
    /// The `frequency` the service expects, or nil for `.preset`,
    /// which sends no clone configuration.
    var frequency: String? {
        switch self {
        case .preset: return nil
        case .cloneOnce: return "once"
        case .cloneEachReply: return "always"
        case .cloned: return "never"
        }
    }

    /// The `voice` field. Server-side cloning requires the literal
    /// `default`; a pre-cloned timbre names itself.
    var name: String? {
        switch self {
        case .preset: return nil
        case .cloneOnce, .cloneEachReply: return "default"
        case .cloned(let id): return id
        }
    }
}
