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
            self.wantsAudio = wantsAudio && targetLanguage != nil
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
    // A socket replacement cannot split the commit of a frame and its
    // submission to URLSession. Capture never waits on this lock. A transport
    // callback may close the client synchronously during the handoff.
    private let handoff = NSRecursiveLock()
    private var isOpen = false
    private var everStarted = false
    /// One lock orders captured PCM across handshakes, stalls and reconnects.
    /// In-flight audio belongs to the old socket; unsent audio can be replayed.
    private var pendingAudio = TranslationAudioBuffer(budget: QwenTranslationClient.reconnectBufferBytes)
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
    private static let handshakeTimeout: TimeInterval = 10
    private static let earlyRetryLimit = 3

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

    /// Only the serial pump touches these fields. Setup and finish cannot
    /// overlap: finish is accepted only after the setup acknowledgement.
    private let outboundQueue = DispatchQueue(label: "call-audio-bridge.outbound")
    private var outboundControl: (generation: Int, text: String)?
    private var inFlightGeneration: Int?

    private var sweepTimer: DispatchSourceTimer?
    private let sweepQueue = DispatchQueue(label: "call-audio-bridge.keepalive")

    var onEvent: (@Sendable (TranslationEvent) -> Void)?
    #if DEBUG
    /// Opt-in protocol trace for deterministic file replay; never enabled by UI.
    var onRawFrameForTesting: (@Sendable (String) -> Void)?
    var outboundSendForTesting: (@Sendable (String, @escaping @Sendable (Error?) -> Void) -> Void)?
    var beforeOutboundEnqueueForTesting: (@Sendable () -> Void)?
    var beforeAudioCommitForTesting: (@Sendable () -> Void)?
    /// Replaces the live connection and its clock. The test drives scheduled
    /// setup deadlines and retries without opening a network connection.
    var offlineScheduleForTesting: (@Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void)?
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
            if unavailable || isOpen {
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

    private func beginSocketChange() {
        handoff.lock()
        lock.lock()
    }

    private func endSocketChange() {
        lock.unlock()
        handoff.unlock()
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
    private func markDead(reason: String? = nil, generation expected: Int,
                          setupTimeout: Bool = false) {
        beginSocketChange()
        guard !isRetired, !isDead, expected == generation,
              !setupTimeout || (!isOpen && !isClosing) else { endSocketChange(); return }
        let failedSetup = !isOpen && !isClosing && reason != nil
            && ((setupTimeout && !everStarted) || reconnectAttempts >= Self.earlyRetryLimit)
        isDead = true
        isOpen = false
        if failedSetup, let reason {
            // Claim this generation before releasing either lock. An ack
            // racing the deadline cannot make the socket usable again.
            isClosing = true
            endSocketChange()
            retire(failure: "Model Studio: could not start a session (\(reason)).")
            return
        }
        let waiting = readyContinuations.values
        readyContinuations.removeAll()
        let current = generation
        endSocketChange()
        for continuation in waiting { continuation.resume(returning: false) }
        settleFinish(error: "Model Studio disconnected before the final transcript.", generation: current)
        guard let reason else { return }
        // Close open translation audio state so queued AI replies can follow
        // after drain even if the socket stays dormant until next speech.
        onEvent?(.audioStreamEnded)
        scheduleReconnect(reason: reason, generation: current)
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
        beginSocketChange()
        guard task == nil, !isRetired, !isClosing, !isReconnecting else { endSocketChange(); return }
        guard let url = config.url else {
            endSocketChange()
            BridgeLog.socket.error("[\(self.diagnosticLabel)] invalid workspace ID")
            retire(failure: "Model Studio: the workspace ID is not valid")
            return
        }
        lastAudioAt = Date()
        openLocked(url: url)
        endSocketChange()
        #if DEBUG
        if offlineScheduleForTesting != nil { return }
        #endif
        startSweepTimer()
        startNetworkWatch()
    }

    private func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        #if DEBUG
        if let offlineScheduleForTesting {
            offlineScheduleForTesting(delay, work)
            return
        }
        #endif
        sweepQueue.asyncAfter(deadline: .now() + delay, execute: work)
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
        isDormant = false
        lastInboundAt = Date()
        lastPingAt = Date()
        pingOutstandingSince = nil
        generation &+= 1
        let opened = generation

        let host = url.host ?? "?"
        BridgeLog.socket.notice("connecting to \(host)")
        // A pong or session.created says nothing about whether the service
        // accepted our settings. Only session.updated satisfies this deadline.
        schedule(after: Self.handshakeTimeout) { [weak self] in
            self?.markDead(reason: "timed out waiting for session.updated",
                           generation: opened, setupTimeout: true)
        }
        #if DEBUG
        if offlineScheduleForTesting != nil {
            sweepQueue.async { [weak self] in self?.sendSessionUpdate(generation: opened) }
            return
        }
        #endif
        task.resume()
        // Both reach for `lock` themselves, so they run after the caller has
        // released it. Hopping off keeps `openLocked` free of a re-entrant
        // lock while still ordering them after the task is installed.
        sweepQueue.async { [weak self] in
            guard let self else { return }
            self.sendSessionUpdate(generation: opened)
            self.receiveNext(generation: opened)
        }
    }

    /// Whether `generation` is still the live socket. A callback from an
    /// older one is reporting a socket that has already been replaced.
    private func isCurrent(_ generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == self.generation && !isDead && !isRetired
    }

    /// Reopens the socket after a drop, unless the caller has retired it.
    ///
    /// The service closes a session that has gone quiet, and a call has quiet
    /// stretches by nature — nobody speaks for a minute, the socket goes, and
    /// from the audio side nothing looks wrong: capture still runs, buffers
    /// still convert, and `sendAudio` still accepts them. The result is a
    /// session that has silently stopped subtitling while claiming to run.
    /// Reopening is what makes a pause in the conversation survivable.
    private func scheduleReconnect(reason: String, generation expected: Int, immediately: Bool = false) {
        beginSocketChange()
        guard generation == expected, !isRetired, !isClosing, !isReconnecting else {
            endSocketChange()
            return
        }
        // Nothing has been handed over for a while: the upload is gated off,
        // so a new socket would sit idle until the service closes it again.
        // Stay closed and let the next audio reopen it.
        if !immediately, everStarted, pendingAudio.bytes == 0,
           Date().timeIntervalSince(lastAudioAt) >= Self.dormantAfter {
            let stale = task
            task = nil
            isDead = true
            isOpen = false
            let wasDormant = isDormant
            isDormant = true
            reconnectAttempts = 0
            reconnectStartedAt = nil
            generation &+= 1
            endSocketChange()
            stale?.cancel(with: .goingAway, reason: nil)
            if !wasDormant {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] no audio for \(Int(Self.dormantAfter))s; "
                        + "leaving the socket closed until speech resumes (\(reason))"
                )
            }
            return
        }
        // A liveness sweep can enter here without a socket error. Stop the
        // old pump immediately, including during the reconnect backoff.
        isDead = true
        isOpen = false
        isReconnecting = true
        isDormant = false
        reconnectAttempts += 1
        let attempt = reconnectAttempts
        if reconnectStartedAt == nil { reconnectStartedAt = Date() }
        endSocketChange()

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

        schedule(after: delay) { [weak self] in
            guard let self else { return }
            self.beginSocketChange()
            guard self.generation == expected, self.isReconnecting,
                  !self.isRetired, !self.isClosing, let url = self.config.url else {
                self.endSocketChange()
                return
            }
            // Drop the old socket before opening the new one: its parked
            // `receive` would otherwise keep a second stream alive.
            let stale = self.task
            self.task = nil
            self.openLocked(url: url)
            self.isReconnecting = false
            self.endSocketChange()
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
            if stranded {
                scheduleReconnect(reason: "socket went away without reopening", generation: pingGeneration)
            } else {
                markDead(reason: "no inbound frame for \(Int(idle))s", generation: pingGeneration)
            }
            return
        }
        if pongOverdue {
            BridgeLog.socket.error(
                "[\(self.diagnosticLabel)] no pong for \(Int(Self.pongTimeout))s"
            )
            markDead(reason: "no pong for \(Int(Self.pongTimeout))s", generation: pingGeneration)
            return
        }
        pingTask?.sendPing { [weak self] error in
            guard let self, self.isCurrent(pingGeneration) else { return }
            if let error {
                guard !self.isClosingNow else { return }
                self.markDead(reason: "ping failed: \(error.localizedDescription)", generation: pingGeneration)
                return
            }
            self.lock.lock()
            if self.generation == pingGeneration { self.pingOutstandingSince = nil }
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
            self?.sweepQueue.async { [weak self] in self?.reopen(reason: "system woke from sleep") }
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

    /// A path change leaves a dormant socket alone. Only acknowledging the
    /// setup resets the retry budget, even when the route keeps changing.
    private func reopen(reason: String) {
        lock.lock()
        let skip = isRetired || isClosing || isDormant || task == nil
        let current = generation
        lock.unlock()
        guard !skip else { return }
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] reopening: \(reason)"
        )
        markDead(reason: reason, generation: current)
    }

    /// Decides what a service `error` frame means for the session.
    ///
    /// The service reports fatal and transient conditions through the same
    /// event, and the socket is closed underneath either way. Reporting every
    /// one as `.failed` retires the whole session at the UI, which is how a
    /// single recoverable 400 used to end subtitling for the rest of a call
    /// while audio capture carried on feeding a socket nobody would reopen.
    private func handleServiceError(_ message: String, generation: Int) {
        // A missing cloned voice must be visible. Never silently change the
        // requested voice or switch model to make an unsuccessful clone look OK.
        if currentConfig.wantsAudio, currentConfig.voice.frequency != nil,
           isMissingClonedVoice(message) {
            retire(failure: message, generation: generation)
            return
        }

        guard isRecoverable(message) else {
            // Retire it: a bad key or an unreachable model is not going to
            // resolve itself, and the idle sweep would otherwise keep
            // reopening the socket to collect the same rejection forever.
            retire(failure: message, generation: generation)
            return
        }

        BridgeLog.socket.notice(
            "service error is recoverable; reopening rather than failing the session"
        )
        markDead(reason: "service error: \(message)", generation: generation)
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
    private func noteInbound(generation: Int) {
        lock.lock()
        if generation == self.generation { lastInboundAt = Date() }
        lock.unlock()
    }

    /// Sends `session.finish` and waits for `session.finished` before closing.
    /// The service drops the last utterance if the socket closes without it.
    func finish() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Register before sending so even a synchronous acknowledgement
                // or a concurrent close wakes every caller.
                lock.lock()
                guard !isRetired, !isClosing || !finishContinuations.isEmpty else {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                let shouldSend = !isClosing
                let available = task != nil && isOpen && !isDead
                let current = generation
                isClosing = true
                finishContinuations.append(continuation)
                lock.unlock()
                guard shouldSend else { return }
                guard available else {
                    settleFinish(error: "Model Studio disconnected before the final transcript.", generation: current)
                    return
                }
                sendControl(["type": "session.finish"], generation: current)
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.settleFinish(error: "Model Studio timed out waiting for the final transcript.", generation: current)
                }
            }
        } onCancel: {
            self.close()
        }
        close()
    }

    func close() {
        retire()
    }

    private func retire(failure: String? = nil, generation expected: Int? = nil) {
        beginSocketChange()
        guard !isRetired, expected == nil || (expected == generation && !isDead) else {
            endSocketChange()
            return
        }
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
        isReconnecting = false
        let closedGeneration = generation
        generation &+= 1
        let pending = pendingAudio.chunks.count
        let lost = pendingAudio.bytes + pendingAudio.discardedBytes
        pendingAudio.removeAll()
        let readyWaiters = readyContinuations.values
        readyContinuations.removeAll()
        let finishWaiters = finishContinuations
        finishContinuations.removeAll()
        endSocketChange()
        // Observers inspect isFailed synchronously and may stop the lane in
        // this callback. Publish failure only after making retirement final.
        if let failure {
            let lane = diagnosticLabel == "unspecified" ? "" : "[\(diagnosticLabel)] "
            let ms = Int((Double(lost) / 32).rounded()) // 16 kHz mono Int16
            let detail = ms > 0 ? " \(ms) ms of audio could not be sent." : ""
            onEvent?(.failed(lane + failure + detail))
        }
        for continuation in readyWaiters { continuation.resume(returning: false) }
        for continuation in finishWaiters { continuation.resume() }
        outboundQueue.async { [weak self] in
            guard let self else { return }
            let inFlight = self.inFlightGeneration != nil
            if pending > 0 || inFlight {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] closed generation=\(closedGeneration) dropping pending=\(pending) inFlight=\(inFlight)"
                )
            }
            self.outboundControl = nil
        }
        timer?.cancel()
        monitor?.cancel()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        task?.cancel(with: .goingAway, reason: nil)
        urlSession.invalidateAndCancel()
    }

    private func settleFinish(error: String? = nil, generation expected: Int) {
        beginSocketChange()
        guard expected == generation, !finishContinuations.isEmpty else { endSocketChange(); return }
        let waiting = finishContinuations
        finishContinuations.removeAll()
        let discarded = pendingAudio.discardedBytes > 0 || pendingAudio.bytes > 0
        if error != nil || discarded {
            isDead = true
            isOpen = false
        }
        endSocketChange()
        if let error {
            onEvent?(.failed(error))
        } else if discarded {
            onEvent?(.failed("Model Studio session ended before all audio was sent."))
        } else {
            onEvent?(.finished)
        }
        for continuation in waiting { continuation.resume() }
    }

    // MARK: - sending

    private func sendSessionUpdate(generation: Int) {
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
        sendControl(["type": "session.update", "session": sessionConfig], generation: generation)
    }

    func sendAudio(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        lock.lock()
        guard !isRetired, !isClosing else { lock.unlock(); return }
        lastAudioAt = Date()
        let wake = isDormant
        let current = generation
        isDormant = false
        // An in-flight send schedules the next pump on completion. An empty
        // queue needs a wake-up, but a backlog never needs one per packet.
        let shouldPump = pendingAudio.bytes == 0 && isOpen && !isDead && task != nil
        let shouldLog = pendingAudio.append(pcm) && noteQueueFullLocked()
        lock.unlock()
        if shouldLog {
            BridgeLog.socket.error(
                "[\(self.diagnosticLabel)] audio queue capped at \(Self.reconnectBufferBytes) bytes; discarding oldest audio"
            )
        }
        if wake {
            sweepQueue.async { [weak self] in
                self?.scheduleReconnect(reason: "audio resumed", generation: current, immediately: true)
            }
        } else if shouldPump {
            #if DEBUG
            beforeOutboundEnqueueForTesting?()
            #endif
            outboundQueue.async { [weak self] in self?.pumpOutbound() }
        }
    }

    /// Whether the queue-full line is due again. Caller holds `lock`.
    private func noteQueueFullLocked() -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastQueueFullLog) >= 1 else { return false }
        lastQueueFullLog = now
        return true
    }

    private var lastQueueFullLog = Date.distantPast

    private func sendControl(_ payload: [String: Any], generation: Int) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        #if DEBUG
        beforeOutboundEnqueueForTesting?()
        #endif
        outboundQueue.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.outboundControl = (generation, text)
            self.pumpOutbound()
        }
    }

    private func pumpOutbound() {
        lock.lock()
        let current = generation
        guard let task, !isDead, !isRetired, inFlightGeneration != current else {
            lock.unlock()
            return
        }
        // Only the serial pump consumes audio. While it encodes a snapshot,
        // capture can append to the FIFO or evict its head to stay in budget.
        let pcm = isOpen ? pendingAudio.chunks.first : nil
        let discarded = pendingAudio.discardedBytes
        lock.unlock()

        let text: String
        if let pcm {
            text = #"{"type":"input_audio_buffer.append","audio":""#
                + pcm.base64EncodedString() + #""}"#
            #if DEBUG
            beforeAudioCommitForTesting?()
            #endif
        } else if let control = outboundControl, control.generation == current {
            text = control.text
        } else {
            return
        }

        handoff.lock()
        defer { handoff.unlock() }
        lock.lock()
        guard generation == current, self.task === task, !isDead, !isRetired else {
            lock.unlock()
            return
        }
        if pcm != nil {
            // A replaced generation leaves the original head for its
            // successor. An overflow, even one replacing it with identical
            // bytes, must instead prepare the new head from scratch.
            guard pendingAudio.discardedBytes == discarded, pendingAudio.popFirst() != nil else {
                lock.unlock()
                outboundQueue.async { [weak self] in self?.pumpOutbound() }
                return
            }
        } else {
            outboundControl = nil
        }
        inFlightGeneration = current
        lock.unlock()
        // Delivery is uncertain from this point on. The socket cannot be
        // replaced until send returns, but capture can already queue more PCM.
        let completion: @Sendable (Error?) -> Void = { [weak self] error in
            self?.finishOutboundSend(error, generation: current)
        }
        #if DEBUG
        if let sendForTesting = outboundSendForTesting {
            sendForTesting(text, completion)
            return
        }
        #endif
        task.send(.string(text), completionHandler: completion)
    }

    private func finishOutboundSend(_ error: Error?, generation: Int) {
        outboundQueue.async { [weak self] in
            guard let self, self.inFlightGeneration == generation else { return }
            self.inFlightGeneration = nil
            if let error { self.handleSendFailure(error, generation: generation) }
            self.pumpOutbound()
        }
    }

    private func handleSendFailure(_ error: Error, generation: Int) {
        // As in `receiveNext`: a send that failed on a socket already
        // replaced is reporting the old connection's death, not the new
        // one's.
        guard isCurrent(generation) else { return }
        guard !isClosingNow else { markDead(generation: generation); return }
        BridgeLog.socket.error(
            "send failed: \(error.localizedDescription)"
        )
        // Not reported as a session failure: the socket is about to be
        // reopened, and a red status for a drop the user never notices would
        // be worse than the drop.
        markDead(reason: "send failed: \(error.localizedDescription)", generation: generation)
    }

    // MARK: - receiving

    private func receiveNext(generation: Int) {
        lock.lock()
        let task = generation == self.generation && !isDead && !isRetired ? self.task : nil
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
                guard !self.isClosingNow else { self.markDead(generation: generation); return }
                BridgeLog.socket.error(
                    "receive failed: \(error.localizedDescription)"
                )
                self.markDead(reason: "receive failed: \(error.localizedDescription)", generation: generation)
            case .success(let message):
                // Any frame at all proves the connection is alive, including
                // the routine ones `handle` ignores.
                self.noteInbound(generation: generation)
                switch message {
                case .string(let text):
                    self.handle(text, generation: generation)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handle(text, generation: generation)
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

    private func handle(_ text: String, generation expected: Int) {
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
              let type = event["type"] as? String, isCurrent(expected) else { return }

        // The provider can still return default translations in ASR-only
        // mode. Suppress the whole output branch, including links, audio
        // and the final text repeated inside a response.done envelope.
        if currentConfig.targetLanguage == nil,
           type.hasPrefix("response.") || type == "conversation.item.created" { return }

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
                    retire(failure: "qwen3.8 did not confirm the requested voice-clone configuration",
                           generation: expected)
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
            guard generation == expected, !isRetired, !isClosing, !isDead else { lock.unlock(); return }
            isOpen = true
            everStarted = true
            // A working session clears the ladder, so the next drop — which
            // on a long call is a separate incident, not a continuation of
            // this one — retries promptly again.
            let wasReconnect = reconnectAttempts > 0
            reconnectAttempts = 0
            let recovery = reconnectStartedAt.map { Date().timeIntervalSince($0) }
            reconnectStartedAt = nil
            let queued = pendingAudio.chunks.count
            let waiting = readyContinuations.values
            readyContinuations.removeAll()
            lock.unlock()
            BridgeLog.socket.notice(
                "session.updated; flushing \(queued) queued buffers\(wasReconnect ? " (after reconnect)" : "")"
            )
            if let recovery {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] recovered in \(String(format: "%.2f", recovery))s"
                )
            }
            outboundQueue.async { [weak self] in self?.pumpOutbound() }
            if isCurrent(expected) { emit(.sessionReady) }
            let ready = isCurrent(expected)
            for continuation in waiting { continuation.resume(returning: ready) }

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
            if isClosingNow {
                settleFinish(generation: expected)
                return
            }
            guard lock.withLock({ generation == expected && isOpen && !isDead }) else {
                markDead(reason: "service closed before session.updated", generation: expected)
                return
            }
            emit(.finished)
            // Unsolicited, this is the service closing a session that went
            // quiet — the exact case where a pause in the conversation
            // otherwise ends the subtitles for good. Only a `finish()` we
            // asked for is the end of the stream; anything else reopens.
            if !isClosingNow {
                BridgeLog.socket.notice(
                    "service finished the session unprompted; reopening"
                )
                markDead(reason: "service closed an idle session", generation: expected)
            }

        case "error":
            let message = (event["error"] as? [String: Any])?["message"] as? String
                ?? text
            BridgeLog.socket.error("service error: \(message)")
            handleServiceError(message, generation: expected)

        default:
            // An event the parser does not know is indistinguishable from a
            // dead socket at the UI, so name it rather than dropping it.
            BridgeLog.socket.notice("unhandled event: \(type)")
        }
    }

    // MARK: - testing

    #if DEBUG
    func receiveFrameForTesting(_ frame: String, generation: Int? = nil) {
        let current = generation ?? lock.withLock { self.generation }
        noteInbound(generation: current)
        handle(frame, generation: current)
    }

    var generationForTesting: Int { lock.withLock { generation } }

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
        beginSocketChange()
        task = nil
        isOpen = false
        isDead = true
        endSocketChange()
    }

    /// The bytes currently held for replay.
    var bufferedBytesForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return pendingAudio.bytes
    }

    /// The chunks currently held for replay, oldest first.
    var bufferedChunksForTesting: [Data] {
        lock.lock(); defer { lock.unlock() }
        return Array(pendingAudio.chunks)
    }

    /// Takes the raw replay queue as if a new session had consumed it.
    func drainBufferForTesting() -> [Data] {
        lock.lock(); defer { lock.unlock() }
        let queued = Array(pendingAudio.chunks)
        pendingAudio.removeAll()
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
        beginSocketChange()
        task = urlSession.webSocketTask(with: URL(string: "wss://example.invalid")!)
        isOpen = true
        everStarted = true
        isDead = false
        isClosing = false
        isRetired = false
        isReconnecting = false
        generation &+= 1
        endSocketChange()
    }

    func outboundStateForTesting() -> (pending: Int, inFlight: Bool) {
        outboundQueue.sync {
            let queued = lock.withLock { pendingAudio.chunks.count }
            return (queued + (outboundControl == nil ? 0 : 1), inFlightGeneration != nil)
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
