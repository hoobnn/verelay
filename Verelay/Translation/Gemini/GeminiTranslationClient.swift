import AppKit
import Foundation
import Network

// MARK: - Gemini Live Translate Client

/// Streams 16 kHz mono Int16 PCM to Google Gemini 4 Live Translate and emits
/// `TranslationEvent`s compatible with `SubtitleModel`, `ResponseAudioRouter`,
/// `DiagnosticsModel`, and `CallAgent`.
nonisolated final class GeminiTranslationClient: NSObject, LiveTranslationSession, URLSessionWebSocketDelegate, @unchecked Sendable {
    enum Auth: Sendable {
        case vertexADC(projectOverride: String)
        case developerAPIKey(String)
    }

    struct Config: Sendable {
        var auth: Auth
        var sourceLanguage: String
        var targetLanguage: String?
        var wantsAudio: Bool
        var phrases: [String: String] = [:]
        var voice: TranslationVoice = .preset
        var presetVoiceName: String = GeminiLiveProtocol.defaultVoiceName
        var echoTargetLanguage: Bool = false
        #if DEBUG
        var customURL: URL? = nil
        var adcAuthOverride: GoogleADCAuth? = nil
        var goAwayQuietInputWindow: TimeInterval = GeminiTranslationClient.defaultGoAwayQuietInputWindow
        var finishDrainMaxSeconds: Double = GeminiTranslationClient.defaultFinishDrainMaxSeconds
        var handshakeTimeout: TimeInterval = GeminiTranslationClient.handshakeTimeout
        var dormantAfter: TimeInterval = GeminiTranslationClient.dormantAfter
        var sweepInterval: TimeInterval = GeminiTranslationClient.defaultSweepInterval
        var idleResetQuietWindow: TimeInterval = GeminiTranslationClient.defaultIdleResetQuietWindow
        #endif
    }

    /// All mutable properties are confined strictly to `GeminiTranslationClient.queue`.
    private final class Connection: @unchecked Sendable {
        let sessionID = UUID().uuidString
        let plannedRotation: Bool
        var task: URLSessionWebSocketTask?
        var accessToken: String?
        var isStarted = false
        var sendInFlight = false
        var hasReceivedInput = false
        var hasProducedVoice = false
        var idleResetAttempted = false
        var lastActiveSpeechSentAt: ContinuousClock.Instant?
        var lastSourceTextAt: ContinuousClock.Instant?
        var lastOutputAt: ContinuousClock.Instant?
        var lastPingAt = Date.distantPast
        var pingOutstandingSince: Date?
        var handshakeTimer: DispatchWorkItem?
        var drainTimer: DispatchWorkItem?
        var isCancelled = false

        init(plannedRotation: Bool) {
            self.plannedRotation = plannedRotation
        }

        func cancel() {
            isCancelled = true
            handshakeTimer?.cancel()
            handshakeTimer = nil
            drainTimer?.cancel()
            drainTimer = nil
            task?.cancel(with: .goingAway, reason: nil)
            task = nil
            isStarted = false
            sendInFlight = false
            pingOutstandingSince = nil
        }

        func hasUnsettledSpeech(at now: ContinuousClock.Instant, window: Double) -> Bool {
            guard let speechAt = lastActiveSpeechSentAt else { return false }
            if let outputAt = lastOutputAt, outputAt >= speechAt { return false }
            return now - speechAt < .seconds(window)
        }

        /// Quiet speech can be transcribed without ever crossing the activity
        /// level, so a source text still awaiting its translation counts too.
        func hasUnsettledSource(at now: ContinuousClock.Instant, window: Double) -> Bool {
            guard let sourceAt = lastSourceTextAt else { return false }
            if let outputAt = lastOutputAt, outputAt >= sourceAt { return false }
            return now - sourceAt < .seconds(window)
        }
    }

    private struct RotationState {
        let cutoverDeadline: ContinuousClock.Instant
        let drainDeadline: ContinuousClock.Instant
    }

    private struct HeldOutput {
        let streamID: String
        var contents: [GeminiLiveProtocol.ServerContent] = []
        /// Non-nil if the connection that produced this output dropped before release.
        var closedStatus: String?
    }

    private struct DrainingHandover {
        let old: Connection
        var held: [HeldOutput] = []
        var totalHeldAudioBytes = 0
        var deadline: ContinuousClock.Instant
        var sawActivity: Bool
        var idleSilenceTicks = 0
        var deferredQuotaRetryReason: String?
        var deferredFailureMessage: String?
        var replacementDroppedWithUnsettledInput = false

        mutating func appendHeld(_ content: GeminiLiveProtocol.ServerContent, streamID: String) {
            let chunkBytes = content.audioChunks.reduce(0) { $0 + $1.count }
            totalHeldAudioBytes += chunkBytes
            if let idx = held.indices.last, held[idx].streamID == streamID, held[idx].closedStatus == nil {
                held[idx].contents.append(content)
            } else {
                held.append(HeldOutput(streamID: streamID, contents: [content]))
            }
        }

        mutating func markHeldClosed(streamID: String, status: String) {
            for idx in held.indices where held[idx].streamID == streamID && held[idx].closedStatus == nil {
                held[idx].closedStatus = status
            }
        }
    }

    private struct FinishState {
        let live: Bool
        let deadline: ContinuousClock.Instant
        let maxSilenceTicks: Int
        var silenceTicks = 0
        var idleSilenceTicks = 0
        var sawActivity = false
        var lostUnsettledInput = false
        var timer: DispatchWorkItem?
    }

    private static let pingInterval: TimeInterval = 5
    private static let pongTimeout: TimeInterval = 9
    private static let defaultSweepInterval: TimeInterval = 5
    private static let handshakeTimeout: TimeInterval = 15
    private static let maximumReconnectDelay: TimeInterval = 8
    private static let dormantAfter: TimeInterval = 10
    /// 5 seconds at 16 kHz mono Int16 — covers OAuth refresh + WS setup + preroll.
    private static let replayBudgetBytes = 160_000
    /// Release a quota-stalled old drain at 3.5 s of queued speech so 1.5 s remains
    /// for reconnection before `pendingAudio` begins discarding frames.
    private static let handoverBufferPressureBytes = 112_000
    /// Tail silence streamed during `finish()` and forced GoAway drain to flush S2ST output.
    private static let defaultFinishDrainMaxSeconds: Double = 7.0
    private static let drainSilence = GeminiLiveProtocol.audioChunkPayload(Data(count: 3_200)) // 100 ms
    private static let earlyRetryLimit = 3
    /// −50 dBFS peak. Buffered audio above it may hold quiet speech, so Stop
    /// must send it rather than treat it as silence.
    private static let audiblePeak = 104
    private static let defaultGoAwayQuietInputWindow: TimeInterval = 3.0
    /// Reset a voice-producing session once after sustained quiet (aligned with
    /// `TranslationProvider.gemini.silenceHangoverSeconds`) to isolate acoustic history.
    private static let defaultIdleResetQuietWindow = TranslationProvider.gemini.silenceHangoverSeconds
    /// Cap buffered output from the replacement connection while draining the old one (~10.6 s at 24 kHz Int16).
    private static let maxHeldHandoverAudioBytes = 512_000
    private static let maxSanitizedErrorLength = 240

    private let config: Config
    private let diagnosticLabel: String
    private let adcAuth: GoogleADCAuth?
    private let goAwayQuietInputWindow: TimeInterval
    private let finishDrainMaxSeconds: Double
    private let handshakeTimeout: TimeInterval
    private let dormantAfter: TimeInterval
    private let sweepInterval: TimeInterval
    private let idleResetQuietWindow: TimeInterval
    private let queue = DispatchQueue(label: "com.ikuyu.verelay.gemini")
    private let stateLock = NSLock()
    private var failedFlag = false
    private var urlSession: URLSession!

    var onEvent: (@Sendable (TranslationEvent) -> Void)?

    private var active: Connection?
    private var idleCandidate: Connection?
    private var rotation: RotationState?
    private var draining: DrainingHandover?
    private var finishState: FinishState?
    private var isRetired = false
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var isFinishing: Bool { !finishWaiters.isEmpty }
    private var isDormant = false
    private var isReconnecting = false
    private var reconnectingPlannedRotation = false
    private var everStarted = false
    private var authRetryAttempted = false
    private var reconnectAttempts = 0
    /// True when a forced handover drained cleanly while replacement was absent due to quota
    /// and zero unsent audio remained, allowing `finishLive()` to complete cleanly.
    private var handoverDrainedCleanlyWithoutActive = false
    private var pendingActiveSpeech = false
    /// Unsent audio is more than silence, though perhaps below the speech level.
    private var pendingAudible = false
    private var lastHandoverLossAt: ContinuousClock.Instant?
    private var lastAudioAt = Date()
    private var lastActiveInputAt: ContinuousClock.Instant?
    private var rotationRecheckTimer: DispatchWorkItem?
    private var idleResetTimer: DispatchWorkItem?
    private var sweepTimer: DispatchSourceTimer?
    private var pathMonitor: NWPathMonitor?
    private var pathSignature: String??
    private var wakeObserver: NSObjectProtocol?

    private var pendingAudio = TranslationAudioBuffer(budget: GeminiTranslationClient.replayBudgetBytes)
    private var receivedInput = false

    private var readyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var audioGate = OutputAudioGate()
    private var segments: StreamSegmentTracker

    init(config: Config, diagnosticLabel: String = "unspecified") {
        self.config = config
        self.diagnosticLabel = diagnosticLabel
        #if DEBUG
        self.goAwayQuietInputWindow = config.goAwayQuietInputWindow
        self.finishDrainMaxSeconds = config.finishDrainMaxSeconds
        self.handshakeTimeout = config.handshakeTimeout
        self.dormantAfter = config.dormantAfter
        self.sweepInterval = config.sweepInterval
        self.idleResetQuietWindow = config.idleResetQuietWindow
        if let override = config.adcAuthOverride {
            self.adcAuth = override
        } else {
            switch config.auth {
            case .vertexADC(let projectOverride):
                self.adcAuth = GoogleADCAuth.shared(projectOverride: projectOverride)
            case .developerAPIKey:
                self.adcAuth = nil
            }
        }
        #else
        self.goAwayQuietInputWindow = Self.defaultGoAwayQuietInputWindow
        self.finishDrainMaxSeconds = Self.defaultFinishDrainMaxSeconds
        self.handshakeTimeout = Self.handshakeTimeout
        self.dormantAfter = Self.dormantAfter
        self.sweepInterval = Self.defaultSweepInterval
        self.idleResetQuietWindow = Self.defaultIdleResetQuietWindow
        switch config.auth {
        case .vertexADC(let projectOverride):
            self.adcAuth = GoogleADCAuth.shared(projectOverride: projectOverride)
        case .developerAPIKey:
            self.adcAuth = nil
        }
        #endif
        segments = StreamSegmentTracker(
            sourceLanguage: config.sourceLanguage,
            targetLanguage: config.targetLanguage
        )
        super.init()

        let callbackQueue = OperationQueue()
        callbackQueue.name = "com.ikuyu.verelay.gemini.websocket"
        callbackQueue.maxConcurrentOperationCount = 1
        let configuration = URLSessionConfiguration.default
        configuration.networkServiceType = .responsiveData
        configuration.waitsForConnectivity = false
        urlSession = URLSession(
            configuration: configuration, delegate: self, delegateQueue: callbackQueue
        )
    }

    var isFailed: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return failedFlag
    }

    private func setFailed(_ value: Bool) {
        stateLock.lock(); failedFlag = value; stateLock.unlock()
    }

    // MARK: - LiveTranslationSession

    func connect() {
        queue.async { [self] in
            guard active == nil, !isRetired else { return }
            lastAudioAt = Date()
            openActive(plannedRotation: false)
            startSweepTimer()
            startNetworkMonitor()
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    if let current = self.active {
                        self.dropActive(
                            current,
                            reason: "system woke from sleep",
                            disposition: .transient,
                            abortDrain: true
                        )
                    } else if self.draining != nil {
                        self.completeDrainingHandover(cutoff: true, reason: "system woke from sleep")
                    }
                }
            }
        }
    }

    func sendAudio(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        queue.async { [self] in
            guard !isRetired, !isFinishing else { return }
            lastAudioAt = Date()
            if SilenceGate.hasActiveSpeech(pcm) {
                lastActiveInputAt = ContinuousClock.now
                pendingActiveSpeech = true
                cancelIdleReset(reason: "speech resumed")
            }
            if SilenceGate.peak(of: pcm) > Self.audiblePeak { pendingAudible = true }
            receivedInput = true
            let priorDiscarded = pendingAudio.discardedBytes
            if pendingAudio.append(pcm) {
                let dropped = pendingAudio.discardedBytes - priorDiscarded
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] gemini replay buffer discarded \(dropped) bytes "
                        + "(totalDiscarded=\(self.pendingAudio.discardedBytes))"
                )
            }
            if isDormant {
                isDormant = false
                scheduleReconnect(reason: "audio resumed", immediately: true, plannedRotation: false)
            }
            if draining != nil, active == nil, draining?.deferredQuotaRetryReason != nil,
               pendingActiveSpeech, pendingAudio.bytes >= Self.handoverBufferPressureBytes {
                completeDrainingHandover(cutoff: segments.isOpen, reason: "replay buffer pressure")
            }
            pump()
        }
    }

    func waitUntilReady(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async { [self] in
                if isRetired || (isFailed && !isReconnecting) {
                    continuation.resume(returning: false)
                    return
                }
                if active?.isStarted == true {
                    continuation.resume(returning: true)
                    return
                }
                let id = UUID()
                readyWaiters[id] = continuation
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.readyWaiters.removeValue(forKey: id)?.resume(returning: false)
                }
            }
        }
    }

    // Include one second of scheduling and send headroom beyond the
    // service's silence clock. A zero-input call needs no artificial audio.
    var liveFinishTimeout: Duration { .seconds(max(2, finishDrainMaxSeconds + 1)) }
    private var finishTotalBudget: Double { max(0.5, finishDrainMaxSeconds + 0.5) }

    func finishLive() async { await finish(live: true) }
    func finish() async { await finish(live: false) }

    /// Streams silence frames to drain the clock-driven S2ST pipeline before
    /// closing. Empirically Vertex AI `v1` does not flush S2ST output on
    /// `audioStreamEnd: true` and stalls subsequent turns, so trailing silence
    /// is used instead. Never emits `.finished` if cancelled, failed, dropped,
    /// or timed out with unsent audio.
    private func finish(live: Bool) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                queue.async { [self] in
                    guard !isRetired else { continuation.resume(); return }
                    finishWaiters.append(continuation)
                    guard finishWaiters.count == 1 else { return }
                    clearPendingRotation()
                    cancelIdleReset(reason: "finishing")
                    let now = ContinuousClock.now
                    let recentHandoverLoss = lastHandoverLossAt.map {
                        now - $0 < .seconds(finishDrainMaxSeconds)
                    } ?? false
                    if !recentHandoverLoss, canFinishImmediately(live: live) {
                        emit(.finished)
                        retire()
                        return
                    }
                    // Keep the total finish budget strictly below `liveFinishTimeout`
                    // so `SubtitleModel.finishAndStop` never times out a healthy drain.
                    let deadline = now + .seconds(finishTotalBudget)
                    let initialSawActivity = draining == nil
                        && (audioGate.isActive || segments.isActive)
                        && !(active?.hasUnsettledSpeech(at: now, window: finishDrainMaxSeconds) ?? false)
                    finishState = FinishState(
                        live: live,
                        deadline: deadline,
                        maxSilenceTicks: Int(finishDrainMaxSeconds * 10),
                        sawActivity: initialSawActivity,
                        lostUnsettledInput: recentHandoverLoss || draining?.replacementDroppedWithUnsettledInput == true
                    )
                    reserveQuotaFinishBudget()
                    stepFinish()
                }
            }
        } onCancel: {
            self.close()
        }
    }

    /// When stopping during a quota-stalled handover with audible buffered input waiting
    /// for the slot, reserve part of the finish budget so the replacement socket
    /// has time to connect, upload, and drain that final speech.
    private func reserveQuotaFinishBudget() {
        guard let state = finishState, let hand = draining, active == nil,
              hand.deferredQuotaRetryReason != nil, pendingAudible, pendingAudio.bytes > 0 else { return }
        let reserveForReplacement = min(finishTotalBudget * 0.55, 4.0)
        let cappedOldDeadline = state.deadline - .seconds(reserveForReplacement)
        if cappedOldDeadline < hand.deadline {
            draining?.deadline = cappedOldDeadline
            if ContinuousClock.now >= cappedOldDeadline {
                completeDrainingHandover(cutoff: segments.isOpen, reason: "finish budget reservation")
            }
        }
    }

    private func canFinishImmediately(live: Bool) -> Bool {
        guard draining == nil,
              finishState?.lostUnsettledInput != true,
              pendingAudio.bytes == 0,
              pendingAudio.discardedBytes == 0,
              !segments.isActive,
              !audioGate.isActive else {
            return false
        }
        if isDormant || handoverDrainedCleanlyWithoutActive {
            return true
        }
        guard live else { return false }
        if !receivedInput { return true }
        guard let conn = active else { return false }
        return !conn.hasReceivedInput && !conn.sendInFlight && (conn.isStarted || conn.plannedRotation)
    }

    /// The socket queue owns the single finish drain for all callers under one
    /// monotonic deadline shared across handover completion and tail silence.
    private func stepFinish() {
        guard !isRetired, var state = finishState else { return }
        let deadlineReached = ContinuousClock.now >= state.deadline

        // Drain the replacement connection in parallel while waiting for an in-flight
        // forced GoAway handover, counting those silence frames toward the shared budget.
        if draining != nil {
            if deadlineReached {
                completeDrainingHandover(cutoff: true, reason: "finish deadline")
                guard !isRetired, let refreshed = finishState else { return }
                state = refreshed
            } else {
                if let conn = active, conn.isStarted, !conn.sendInFlight,
                   pendingAudio.bytes == 0, conn.hasReceivedInput {
                    send(Self.drainSilence, on: conn)
                    state.silenceTicks += 1
                    finishState = state
                }
                scheduleNextFinishTick()
                return
            }
        }

        if canFinishImmediately(live: state.live) {
            emit(.finished)
            retire()
            return
        }

        // If nothing remains on the replacement side, report any unsettled input
        // lost during handover immediately instead of sending idle tail silence.
        if state.lostUnsettledInput, pendingAudio.bytes == 0,
           !segments.isActive, !audioGate.isActive,
           active.map({ !$0.hasReceivedInput && !$0.sendInFlight }) ?? true {
            flushOpenAudioAndSegments(status: "interrupted", streamID: active?.sessionID)
            fail("Gemini session disconnected before finishing.")
            return
        }

        guard let conn = active else {
            if isReconnecting, reconnectingPlannedRotation, !deadlineReached {
                scheduleNextFinishTick()
                return
            }
            flushOpenAudioAndSegments(status: "interrupted", streamID: nil)
            fail("Gemini session disconnected before finishing.")
            return
        }

        if !conn.isStarted {
            if conn.plannedRotation, !deadlineReached {
                scheduleNextFinishTick()
                return
            }
            flushOpenAudioAndSegments(status: "interrupted", streamID: conn.sessionID)
            fail("Gemini session disconnected before finishing.")
            return
        }

        let pending = conn.sendInFlight || pendingAudio.bytes > 0
        if pending && deadlineReached {
            flushOpenAudioAndSegments(status: "interrupted", streamID: conn.sessionID)
            fail("Gemini session ended before all audio was sent.")
            return
        }

        let outputActive = segments.isActive || audioGate.isActive
        if outputActive {
            // Active playback/segments delay exit without fabricating completion output
            // for pre-finish replayed content.
            state.idleSilenceTicks = 0
        }

        if !pending {
            let settledAfterActivity = state.sawActivity && !outputActive && state.idleSilenceTicks >= 15
            if settledAfterActivity || state.silenceTicks >= state.maxSilenceTicks {
                flushOpenAudioAndSegments(status: "completed", streamID: conn.sessionID)
                if state.lostUnsettledInput {
                    fail("Gemini session disconnected before finishing.")
                } else if pendingAudio.discardedBytes > 0 {
                    fail("Gemini session ended before all audio was sent.")
                } else {
                    emit(.finished)
                    retire()
                }
                return
            }
            if deadlineReached {
                // If handover consumed part of the finish budget so the replacement never got
                // a full silence drain while uploaded speech is still unsettled, report incomplete
                // finish rather than claiming success silently.
                // The speech predates Stop, so its window has to span the finish budget as well.
                // Timer slack alone may cost a few ticks; that is not starvation.
                let starvedTail = state.silenceTicks * 10 < state.maxSilenceTicks * 9
                    && conn.hasUnsettledSpeech(
                        at: ContinuousClock.now, window: finishDrainMaxSeconds + finishTotalBudget
                    )
                flushOpenAudioAndSegments(status: starvedTail ? "interrupted" : "completed", streamID: conn.sessionID)
                if state.lostUnsettledInput {
                    fail("Gemini session disconnected before finishing.")
                } else if starvedTail || pendingAudio.discardedBytes > 0 {
                    fail("Gemini session ended before all audio was sent.")
                } else {
                    emit(.finished)
                    retire()
                }
                return
            }
            send(Self.drainSilence, on: conn)
            state.silenceTicks += 1
            if state.sawActivity && !outputActive {
                state.idleSilenceTicks += 1
            }
        }
        finishState = state
        scheduleNextFinishTick()
    }

    private func scheduleNextFinishTick() {
        guard !isRetired, finishState != nil else { return }
        finishState?.timer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.stepFinish()
        }
        finishState?.timer = item
        queue.asyncAfter(deadline: .now() + 0.1, execute: item)
    }

    func close() {
        queue.async { [self] in retire() }
    }

    private func retire() {
        guard !isRetired else { return }
        isRetired = true
        setFailed(true)
        clearPendingRotation()
        cancelIdleReset(reason: "retired")
        finishState?.timer?.cancel()
        finishState = nil
        sweepTimer?.cancel()
        sweepTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
        active?.cancel()
        active = nil
        draining?.old.cancel()
        draining = nil
        pendingAudio.removeAll()
        pendingActiveSpeech = false
        pendingAudible = false
        resolveReady(false)
        let waiting = finishWaiters
        finishWaiters.removeAll()
        for continuation in waiting { continuation.resume() }
        urlSession.invalidateAndCancel()
    }

    // MARK: - Connection Lifecycle

    private func openActive(plannedRotation: Bool) {
        guard !isRetired else { return }
        clearPendingRotation()
        cancelIdleReset(reason: "opening active")
        isDormant = false
        handoverDrainedCleanlyWithoutActive = false
        setFailed(false)
        let conn = Connection(plannedRotation: plannedRotation)
        active = conn
        startConnection(conn)
    }

    private func startConnection(_ conn: Connection) {
        guard !isRetired, !conn.isCancelled else { return }
        conn.lastPingAt = Date()
        switch config.auth {
        case .developerAPIKey(let apiKey):
            conn.accessToken = nil
            openSocket(endpoint: .developer(apiKey: apiKey), on: conn)
        case .vertexADC:
            guard let adcAuth else {
                if conn === active {
                    fail("Gemini ADC authentication is not configured.")
                }
                return
            }
            let canRetry = reconnectAttempts < Self.earlyRetryLimit
            Task { [weak self] in
                do {
                    let result = try await adcAuth.accessToken()
                    self?.queue.async { [weak self] in
                        guard let self, !self.isRetired, !conn.isCancelled, self.owns(conn) else { return }
                        conn.accessToken = result.token
                        self.openSocket(
                            endpoint: .vertex(
                                projectID: result.resourceProject,
                                quotaProjectID: result.quotaProject,
                                accessToken: result.token
                            ),
                            on: conn
                        )
                    }
                } catch let authError as GoogleADCAuth.AuthError {
                    let message: String
                    if authError.isTransient && canRetry {
                        message = authError.failure.fallbackDescription
                    } else {
                        message = await MainActor.run { authError.failure.localizedMessage }
                    }
                    self?.queue.async { [weak self] in
                        guard let self, !self.isRetired, !conn.isCancelled else { return }
                        self.handleConnectionClose(
                            conn,
                            summary: authError.isTransient ? message : "Gemini ADC: \(message)",
                            disposition: authError.isTransient ? .transient : .fatal
                        )
                    }
                } catch {
                    self?.queue.async { [weak self] in
                        guard let self, !self.isRetired, !conn.isCancelled else { return }
                        self.handleConnectionClose(conn, summary: "ADC token refresh failed", disposition: .transient)
                    }
                }
            }
        }
    }

    private func openSocket(endpoint: GeminiLiveProtocol.Endpoint, on conn: Connection) {
        guard !isRetired, !conn.isCancelled, owns(conn) else { return }
        #if DEBUG
        let request = GeminiLiveProtocol.makeWebSocketRequest(
            endpoint: endpoint,
            customURL: config.customURL
        )
        #else
        let request = GeminiLiveProtocol.makeWebSocketRequest(endpoint: endpoint)
        #endif
        let wsTask = urlSession.webSocketTask(with: request)
        conn.task = wsTask
        conn.sendInFlight = false
        let setup = GeminiLiveProtocol.setupPayload(
            modelResource: endpoint.modelResource,
            sourceLanguage: config.sourceLanguage,
            targetLanguage: config.targetLanguage,
            echoTargetLanguage: config.echoTargetLanguage,
            phrases: config.phrases,
            voice: config.voice,
            presetVoiceName: config.presetVoiceName
        )

        let modeDesc = config.targetLanguage == nil ? "transcribe" : "translate"
        let targetDesc = config.targetLanguage.map(GeminiLiveProtocol.mapLanguageCode) ?? "none"
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] connecting to gemini-4-live-translate "
                + "(\(modeDesc) \(self.config.sourceLanguage)→\(targetDesc))"
        )

        wsTask.resume()
        receive(on: conn)
        startHandshakeTimer(on: conn)
        send(setup, on: conn)
    }

    private func owns(_ conn: Connection) -> Bool {
        conn === active || conn === idleCandidate || conn === draining?.old
    }

    private func startHandshakeTimer(on conn: Connection) {
        conn.handshakeTimer?.cancel()
        let item = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn, !conn.isCancelled, !conn.isStarted, !self.isRetired else { return }
            self.handleConnectionClose(conn, summary: "setupComplete timed out", disposition: .transient)
        }
        conn.handshakeTimer = item
        queue.asyncAfter(deadline: .now() + handshakeTimeout, execute: item)
    }

    private func resolveReady(_ ready: Bool) {
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: ready) }
    }

    private func clearPendingRotation() {
        rotation = nil
        rotationRecheckTimer?.cancel()
        rotationRecheckTimer = nil
    }

    private func cancelIdleReset(reason: String) {
        idleResetTimer?.cancel()
        idleResetTimer = nil
        if let candidate = idleCandidate {
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] cancelled idle gemini reset candidate (\(reason))"
            )
            candidate.cancel()
            idleCandidate = nil
        }
    }

    private func dropActive(
        _ conn: Connection,
        reason: String,
        disposition: GeminiLiveProtocol.CloseDisposition,
        abortDrain: Bool = false
    ) {
        guard conn === active, !isRetired else { return }
        cancelIdleReset(reason: "active dropped")
        let safeReason = sanitizeError(reason)
        let usedToken = conn.accessToken
        let wasUnstartedPlanned = conn.plannedRotation && !conn.isStarted
        let hadDraining = draining != nil

        // Unified handover-overlap recovery: while the old socket is draining, keep it alive
        // and recover the replacement (or defer fatal failure) until the old drain completes.
        if hadDraining, !abortDrain {
            draining?.markHeldClosed(streamID: conn.sessionID, status: "interrupted")
            if conn.hasUnsettledSpeech(at: ContinuousClock.now, window: finishDrainMaxSeconds) {
                draining?.replacementDroppedWithUnsettledInput = true
                finishState?.lostUnsettledInput = true
            }
            conn.cancel()
            active = nil

            if GeminiLiveProtocol.isQuotaError(safeReason) {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] replacement gemini socket hit quota during handover "
                        + "(\(safeReason)); waiting for old socket to release slot"
                )
                draining?.deferredQuotaRetryReason = safeReason
                reserveQuotaFinishBudget()
                if !isFinishing, pendingActiveSpeech, pendingAudio.bytes >= Self.handoverBufferPressureBytes {
                    completeDrainingHandover(cutoff: segments.isOpen, reason: "replay buffer pressure")
                }
                return
            }
            if disposition == .transient || disposition == .inactivity {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] replacement gemini socket dropped during handover "
                        + "(\(String(describing: disposition)): \(safeReason)); reconnecting while old socket drains"
                )
                if !isFinishing {
                    handleTransientFailure(reason: safeReason, plannedRotation: true)
                }
                return
            }
            if disposition == .authInvalid, !isFinishing, !authRetryAttempted, let adcAuth, let usedToken {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] replacement gemini socket auth rejected during handover; "
                        + "refreshing ADC token while old socket drains"
                )
                refreshADCTokenAndReconnect(adcAuth: adcAuth, usedToken: usedToken, plannedRotation: true)
                return
            }
            let deferredMessage = formatFailureMessage(safeReason, disposition: disposition)
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] deferring replacement failure until handover drain completes: \(deferredMessage)"
            )
            draining?.deferredFailureMessage = deferredMessage
            return
        }

        // A planned-rotation replacement that hits concurrent quota right after the old socket
        // closes can briefly see stale server-side slot accounting; retry with backoff before failing.
        let finishHasBudget = finishState.map { ContinuousClock.now < $0.deadline } ?? true
        if !hadDraining, !abortDrain, wasUnstartedPlanned,
           GeminiLiveProtocol.isQuotaError(safeReason), finishHasBudget {
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] planned replacement gemini socket hit quota before setup "
                    + "(\(safeReason)); retrying with backoff"
            )
            clearPendingRotation()
            conn.cancel()
            active = nil
            handleTransientFailure(reason: safeReason, plannedRotation: true)
            return
        }

        // Always clear pending GoAway rotation when dropping the active socket so
        // a dormant client can never be spuriously resurrected by `sweep()`.
        clearPendingRotation()
        if hadDraining {
            draining?.markHeldClosed(streamID: conn.sessionID, status: "interrupted")
        }
        conn.cancel()
        active = nil
        if hadDraining {
            completeDrainingHandover(
                cutoff: true,
                reason: abortDrain ? safeReason : "replacement fatal"
            )
        } else {
            flushOpenAudioAndSegments(status: "interrupted", streamID: conn.sessionID)
        }

        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] gemini socket closed (\(String(describing: disposition))): \(safeReason)"
        )

        if isFinishing {
            fail("Gemini session disconnected before finishing.")
            return
        }
        let preservePlayback = hadDraining || wasUnstartedPlanned
        switch disposition {
        case .fatal:
            fail(formatFailureMessage(safeReason, disposition: .fatal))
            return
        case .authInvalid:
            if !authRetryAttempted, let adcAuth, let usedToken {
                refreshADCTokenAndReconnect(adcAuth: adcAuth, usedToken: usedToken, plannedRotation: preservePlayback)
                return
            }
            fail(formatFailureMessage(safeReason, disposition: .authInvalid))
            return
        case .inactivity:
            if everStarted, pendingAudio.bytes == 0, Date().timeIntervalSince(lastAudioAt) >= dormantAfter {
                isDormant = true
                reconnectAttempts = 0
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] gemini idle close; dormant until speech resumes"
                )
                return
            }
            // A close before setup is a failed attempt, even when the
            // service calls the reason inactivity.
            handleTransientFailure(reason: safeReason, plannedRotation: preservePlayback)
            return
        case .transient:
            handleTransientFailure(reason: safeReason, plannedRotation: preservePlayback)
        }
    }

    private func refreshADCTokenAndReconnect(
        adcAuth: GoogleADCAuth,
        usedToken: String,
        plannedRotation: Bool
    ) {
        authRetryAttempted = true
        Task { [weak self] in
            await adcAuth.invalidateIfCurrent(usedToken)
            self?.queue.async { [weak self] in
                self?.scheduleReconnect(
                    reason: "refreshing expired ADC token",
                    immediately: true,
                    plannedRotation: plannedRotation
                )
            }
        }
    }

    private func formatFailureMessage(
        _ safeReason: String,
        disposition: GeminiLiveProtocol.CloseDisposition
    ) -> String {
        if isFinishing {
            return "Gemini session disconnected before finishing."
        }
        if disposition == .authInvalid {
            return "Gemini authentication rejected: \(safeReason)"
        }
        return safeReason.hasPrefix("Gemini ADC:") ? safeReason : "Gemini: \(safeReason)"
    }

    private func handleTransientFailure(
        reason: String,
        immediately: Bool = false,
        plannedRotation: Bool
    ) {
        let safeReason = sanitizeError(reason)
        guard reconnectAttempts < Self.earlyRetryLimit else {
            let message = pendingAudio.setupFailure(
                "Gemini connection failed before ready: \(safeReason)",
                label: diagnosticLabel,
                sampleRate: 16_000
            )
            // Never abort a still-draining old socket or discard held replies when
            // replacement retries exhaust; report failure once handover finishes delivering.
            if draining != nil {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] replacement retries exhausted during handover; deferring failure: \(message)"
                )
                draining?.deferredFailureMessage = message
                return
            }
            fail(message)
            return
        }
        scheduleReconnect(reason: safeReason, immediately: immediately, plannedRotation: plannedRotation)
    }

    private func scheduleReconnect(
        reason: String,
        immediately: Bool = false,
        plannedRotation: Bool
    ) {
        guard !isRetired, !isReconnecting else { return }
        if everStarted, !immediately, draining == nil, pendingAudio.bytes == 0,
           Date().timeIntervalSince(lastAudioAt) >= dormantAfter {
            isDormant = true
            reconnectAttempts = 0
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] no audio for \(Int(self.dormantAfter))s; leaving gemini socket dormant"
            )
            return
        }
        isReconnecting = true
        reconnectingPlannedRotation = plannedRotation
        reconnectAttempts += 1
        let delay = immediately ? 0 : min(
            Self.maximumReconnectDelay, pow(2, Double(reconnectAttempts - 1)) * 0.25
        )
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.isReconnecting = false
            self.reconnectingPlannedRotation = false
            guard !self.isRetired, self.active == nil else { return }
            self.openActive(plannedRotation: plannedRotation)
        }
    }

    // MARK: - GoAway Handover

    private func rotateIfReady() {
        guard let rot = rotation, let current = active,
              !isRetired, !isFinishing, draining == nil else { return }
        let nowClock = ContinuousClock.now
        let deadlineReached = nowClock >= rot.cutoverDeadline
        let hasPendingSend = current.sendInFlight || pendingAudio.bytes > 0
        let outputIdle = !audioGate.isActive && !segments.isActive
        let quietDuration: Duration? = lastActiveInputAt.map { nowClock - $0 }
        let inputQuiet = quietDuration.map { $0 >= .seconds(goAwayQuietInputWindow) } ?? true

        // Do not close the old connection gracefully while recently uploaded speech has
        // not yet produced completion output and is still inside the expected S2ST tail window.
        let hasUnsettledSpeech = current.hasUnsettledSpeech(at: nowClock, window: finishDrainMaxSeconds)
            || current.hasUnsettledSource(at: nowClock, window: finishDrainMaxSeconds)

        let quietDesc = quietDuration.map { String(format: "%.1fs", Self.seconds($0)) } ?? "none"
        if !hasPendingSend && outputIdle && inputQuiet && !hasUnsettledSpeech {
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] rotating gemini session after GoAway "
                    + "(forced=false, quiet=\(quietDesc))"
            )
            clearPendingRotation()
            current.cancel()
            openActive(plannedRotation: true)
            return
        }

        guard deadlineReached else {
            scheduleRotationRecheck()
            return
        }

        // Forced cutover: route new audio to a replacement connection while draining
        // the old socket with trailing silence so in-flight utterances still arrive
        // before any replacement output is released downstream.
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] rotating gemini session after GoAway "
                + "(forced=true, quiet=\(quietDesc), pendingBytes=\(self.pendingAudio.bytes), "
                + "outputActive=\(!outputIdle), unsettledSpeech=\(hasUnsettledSpeech))"
        )
        clearPendingRotation()

        let next = Connection(plannedRotation: true)
        active = next
        startConnection(next)

        let needsDrain = current.isStarted
            && (current.hasReceivedInput || audioGate.isActive || segments.isActive || current.sendInFlight)
        guard needsDrain else {
            current.cancel()
            return
        }

        let cappedDrainDeadline = min(rot.drainDeadline, nowClock + .seconds(finishDrainMaxSeconds))
        draining = DrainingHandover(
            old: current,
            deadline: cappedDrainDeadline,
            sawActivity: !hasUnsettledSpeech
                && (audioGate.isActive || segments.isActive)
        )
        stepOldDrain(old: current)
    }

    private func stepOldDrain(old: Connection) {
        guard var hand = draining, hand.old === old, !old.isCancelled, !isRetired else { return }
        let now = ContinuousClock.now
        if now >= hand.deadline {
            completeDrainingHandover(cutoff: true, reason: "drain deadline")
            return
        }
        let outputActive = audioGate.isActive || segments.isActive
        if outputActive {
            hand.idleSilenceTicks = 0
            draining = hand
        }
        let unsettled = old.hasUnsettledSpeech(at: now, window: finishDrainMaxSeconds)
        let minIdleTicks = min(30, max(15, Int(finishDrainMaxSeconds * 10)))
        if !old.sendInFlight, hand.sawActivity, !unsettled, !outputActive, hand.idleSilenceTicks >= minIdleTicks {
            completeDrainingHandover(cutoff: false, reason: "drain settled")
            return
        }
        if !old.sendInFlight {
            send(Self.drainSilence, on: old)
            if hand.sawActivity && !unsettled && !outputActive {
                hand.idleSilenceTicks += 1
                draining = hand
            }
        }
        let item = DispatchWorkItem { [weak self, weak old] in
            guard let self, let old else { return }
            self.stepOldDrain(old: old)
        }
        old.drainTimer?.cancel()
        old.drainTimer = item
        queue.asyncAfter(deadline: .now() + 0.1, execute: item)
    }

    private func completeDrainingHandover(cutoff: Bool, reason: String) {
        guard let hand = draining else { return }
        draining = nil
        let now = ContinuousClock.now
        let oldLostOutput = segments.isOpen || hand.old.hasUnsettledSpeech(at: now, window: finishDrainMaxSeconds)
        // Keep already-received valid PCM playing out cleanly instead of flushing it on planned rotation;
        // only incomplete segments cut off at the deadline are marked interrupted.
        emitAudioActions(audioGate.closeIfActive(), closeStatus: "completed", streamID: hand.old.sessionID)
        let segmentStatus = cutoff ? "interrupted" : "completed"
        for event in segments.closeOpen(status: segmentStatus) {
            emit(event)
        }
        hand.old.cancel()

        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] gemini handover drain complete "
                + "(reason=\(reason), cutoff=\(cutoff), heldStreams=\(hand.held.count), "
                + "heldAudioBytes=\(hand.totalHeldAudioBytes))"
        )

        guard !isRetired else { return }

        // Deliver any already-received replacement output in arrival order even if
        // its connection subsequently dropped before handover completed. Reception-time
        // facts (lastOutputAt, authRetryAttempted, finishState.sawActivity) were already
        // recorded on arrival and are not rewritten during replay.
        var lastReplayedStreamID: String?
        var droppedHeldWasIncomplete = false
        for stream in hand.held {
            segments.resetStream(stream.streamID)
            emit(.sessionReady)
            lastReplayedStreamID = stream.streamID
            for content in stream.contents {
                _ = apply(content, streamID: stream.streamID)
            }
            if let closedStatus = stream.closedStatus {
                if segments.isOpen {
                    droppedHeldWasIncomplete = true
                }
                // Keep already-received valid PCM playing out cleanly instead of flushing it.
                emitAudioActions(audioGate.closeIfActive(), closeStatus: "completed", streamID: stream.streamID)
                for event in segments.closeOpen(status: closedStatus) {
                    emit(event)
                }
            }
        }

        let lostOutput = hand.replacementDroppedWithUnsettledInput || oldLostOutput || droppedHeldWasIncomplete
        if lostOutput {
            if isFinishing {
                finishState?.lostUnsettledInput = true
            } else {
                lastHandoverLossAt = now
            }
        }

        if let failureMessage = hand.deferredFailureMessage {
            fail(failureMessage)
            return
        }

        if let current = active {
            if current.isStarted {
                if lastReplayedStreamID != current.sessionID {
                    segments.resetStream(current.sessionID)
                    emit(.sessionReady)
                }
                pump()
                if rotation != nil {
                    rotateIfReady()
                } else {
                    evaluateIdleReset()
                }
            }
        } else if isFinishing {
            if !lostOutput, !pendingAudible, pendingAudio.discardedBytes == 0 {
                pendingAudio.removeAll()
                handoverDrainedCleanlyWithoutActive = true
            } else if let retryReason = hand.deferredQuotaRetryReason, pendingAudible, pendingAudio.bytes > 0 {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] slot freed after quota (\(retryReason)); opening replacement to finish buffered speech"
                )
                openActive(plannedRotation: true)
            }
        } else if let retryReason = hand.deferredQuotaRetryReason {
            handleTransientFailure(
                reason: retryReason,
                immediately: reconnectAttempts == 0,
                plannedRotation: true
            )
        }
    }

    private func scheduleRotationRecheck() {
        guard rotationRecheckTimer == nil, rotation != nil, !isRetired else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.rotationRecheckTimer = nil
            self.rotateIfReady()
        }
        rotationRecheckTimer = item
        queue.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    // MARK: - Idle Session Reset

    /// Checks whether a voice-producing translation session has settled long enough
    /// to warm a fresh replacement socket; arms a one-shot timer if still inside the
    /// quiet window. The healthy `active` socket stays live until the candidate finishes
    /// `setupComplete`, so transient or quota failures simply abandon the reset.
    private func evaluateIdleReset() {
        guard config.targetLanguage != nil, config.wantsAudio,
              idleResetQuietWindow > 0,
              idleCandidate == nil,
              let current = active, current.isStarted,
              current.hasProducedVoice, !current.idleResetAttempted,
              rotation == nil, draining == nil, !isRetired, !isFinishing else { return }

        let now = ContinuousClock.now
        guard let elapsed = idleQuietElapsed(for: current, at: now) else { return }
        let remaining = idleResetQuietWindow - elapsed
        if remaining > 0 {
            armIdleResetTimerIfNeeded(after: remaining)
            return
        }

        guard !current.sendInFlight, pendingAudio.bytes == 0 else {
            armIdleResetTimerIfNeeded(after: 0.15)
            return
        }

        idleResetTimer?.cancel()
        idleResetTimer = nil
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] preparing idle gemini reset candidate after "
                + "\(String(format: "%.1f", elapsed))s quiet"
        )
        let candidate = Connection(plannedRotation: true)
        idleCandidate = candidate
        startConnection(candidate)
    }

    /// Quiet duration since the latest voice, speech upload, source-only ASR, or output.
    private func idleQuietElapsed(
        for conn: Connection,
        at now: ContinuousClock.Instant
    ) -> TimeInterval? {
        guard let latest = [
            lastActiveInputAt,
            conn.lastActiveSpeechSentAt,
            conn.lastSourceTextAt,
            conn.lastOutputAt,
        ].compactMap({ $0 }).max() else {
            return nil
        }
        return Self.seconds(now - latest)
    }

    private func armIdleResetTimerIfNeeded(after delay: TimeInterval) {
        guard idleResetTimer == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.idleResetTimer = nil
            self.evaluateIdleReset()
        }
        idleResetTimer = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func completeIdleReset(candidate: Connection) {
        guard candidate === idleCandidate, !isRetired else { return }
        let now = ContinuousClock.now
        guard let old = active, old.isStarted, old.hasProducedVoice,
              !old.sendInFlight, pendingAudio.bytes == 0,
              let elapsed = idleQuietElapsed(for: old, at: now),
              elapsed >= idleResetQuietWindow else {
            cancelIdleReset(reason: "activity resumed before swap")
            return
        }

        // Flush any closed-out trailing audioGate/segments whose sample-count hangover
        // paused after SilenceGate stopped uploading, keeping already-received PCM intact.
        flushOpenAudioAndSegments(status: "completed", streamID: old.sessionID)
        idleCandidate = nil
        old.cancel()
        active = candidate
        segments.resetStream(candidate.sessionID)
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] swapped to fresh idle gemini session after "
                + "\(String(format: "%.1f", elapsed))s quiet"
        )
        emit(.sessionReady)
    }

    private func abandonIdleCandidate(_ conn: Connection, reason: String) {
        guard conn === idleCandidate, !isRetired else { return }
        let safeReason = sanitizeError(reason)
        BridgeLog.socket.notice(
            "[\(self.diagnosticLabel)] idle reset candidate failed (\(safeReason)); keeping active session"
        )
        idleResetTimer?.cancel()
        idleResetTimer = nil
        conn.cancel()
        idleCandidate = nil
        active?.idleResetAttempted = true
    }

    private static func isSessionTimeLimitError(_ reason: String) -> Bool {
        let lowered = reason.lowercased()
        let authMarkers = ["token", "credential", "auth", "api key", "api_key"]
        if authMarkers.contains(where: { lowered.contains($0) }) { return false }
        let markers = ["time limit", "session expired", "session duration", "deadline", "going away"]
        return markers.contains(where: { lowered.contains($0) })
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private func fail(_ message: String) {
        guard !isRetired else { return }
        let safe = sanitizeError(message)
        BridgeLog.socket.error(
            "[\(self.diagnosticLabel)] gemini failed: \(safe)"
        )
        setFailed(true)
        emit(.failed(safe))
        retire()
    }

    /// Strips active credentials and Google token patterns before any error
    /// reaches `BridgeLog` (which is public) or UI.
    private func sanitizeError(_ raw: String) -> String {
        var result = raw
        if case .developerAPIKey(let key) = config.auth, !key.isEmpty {
            result = result.replacingOccurrences(of: key, with: "[redacted]")
        }
        for token in [active?.accessToken, idleCandidate?.accessToken, draining?.old.accessToken].compactMap({ $0 })
            where !token.isEmpty {
            result = result.replacingOccurrences(of: token, with: "[redacted]")
        }
        for (pattern, replacement) in [
            (#"(?i)bearer\s+[A-Za-z0-9._~+/-]+=*"#, "Bearer [redacted]"),
            (#"(?:ya29\.[A-Za-z0-9._-]+|AIza[A-Za-z0-9_-]{10,})"#, "[redacted]"),
        ] {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        result = result
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if result.count > Self.maxSanitizedErrorLength {
            result = String(result.prefix(Self.maxSanitizedErrorLength)) + "…"
        }
        return result
    }

    // MARK: - Keepalive & Network Monitoring

    private func startSweepTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let intervalMs = max(20, Int(sweepInterval * 1000))
        timer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(500, intervalMs))
        )
        timer.setEventHandler { [weak self] in self?.sweep() }
        sweepTimer = timer
        timer.resume()
    }

    private func sweep() {
        guard !isRetired else { return }
        if rotation != nil, active != nil {
            rotateIfReady()
        } else {
            evaluateIdleReset()
        }
        guard let conn = active, conn.isStarted, let wsTask = conn.task else { return }
        let now = Date()
        if let since = conn.pingOutstandingSince {
            if now.timeIntervalSince(since) >= Self.pongTimeout {
                dropActive(conn, reason: "no pong for \(Int(Self.pongTimeout))s", disposition: .transient)
            }
            return
        }
        guard now.timeIntervalSince(conn.lastPingAt) >= Self.pingInterval else { return }
        conn.lastPingAt = now
        conn.pingOutstandingSince = now
        wsTask.sendPing { [weak self, weak conn] error in
            guard let self, let conn else { return }
            self.queue.async {
                guard conn === self.active, !conn.isCancelled else { return }
                if let error {
                    self.dropActive(conn, reason: "ping failed: \(error.localizedDescription)", disposition: .transient)
                } else {
                    conn.pingOutstandingSince = nil
                }
            }
        }
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let signature: String? = path.status == .satisfied
                ? path.availableInterfaces
                    .map(\.name)
                    .filter { !$0.hasPrefix("awdl") && !$0.hasPrefix("utun") && !$0.hasPrefix("llw") }
                    .sorted()
                    .joined(separator: ",")
                : nil
            self.queue.async {
                guard !self.isRetired else { return }
                defer { self.pathSignature = signature }
                guard let previous = self.pathSignature, previous != signature, signature != nil else { return }
                if let current = self.active {
                    self.dropActive(
                        current,
                        reason: "network path changed",
                        disposition: .transient,
                        abortDrain: true
                    )
                } else if self.draining != nil {
                    self.completeDrainingHandover(cutoff: true, reason: "network path changed")
                }
            }
        }
        pathMonitor = monitor
        monitor.start(queue: queue)
    }

    // MARK: - Outbound Queue

    private func pump() {
        guard let conn = active, !conn.sendInFlight, conn.isStarted, let pcm = pendingAudio.popFirst() else { return }
        if pendingAudio.bytes == 0 {
            pendingActiveSpeech = false
            pendingAudible = false
        }
        conn.hasReceivedInput = true
        if SilenceGate.hasActiveSpeech(pcm) {
            conn.lastActiveSpeechSentAt = ContinuousClock.now
        }
        send(GeminiLiveProtocol.audioChunkPayload(pcm), on: conn)
    }

    private func send(_ text: String, on conn: Connection) {
        guard let wsTask = conn.task, !conn.isCancelled else { return }
        conn.sendInFlight = true
        wsTask.send(.string(text)) { [weak self, weak conn] error in
            guard let self, let conn else { return }
            self.queue.async {
                guard !conn.isCancelled, conn.task === wsTask else { return }
                conn.sendInFlight = false
                if let error, !self.isRetired {
                    self.handleSocketFailure(conn: conn, task: wsTask, error: error)
                    return
                }
                if conn === self.active {
                    self.pump()
                }
            }
        }
    }

    // MARK: - Inbound Receive & Delegate

    private func receive(on conn: Connection) {
        guard !conn.isCancelled, let wsTask = conn.task else { return }
        wsTask.receive { [weak self, weak conn] result in
            guard let self, let conn else { return }
            self.queue.async {
                guard !conn.isCancelled, conn.task === wsTask else { return }
                switch result {
                case .failure(let error):
                    if self.isRetired { self.setFailed(true); return }
                    self.handleSocketFailure(conn: conn, task: wsTask, error: error)
                case .success(let message):
                    switch message {
                    case .data(let data): self.handle(data, on: conn)
                    case .string(let text): self.handle(Data(text.utf8), on: conn)
                    @unknown default: break
                    }
                    self.receive(on: conn)
                }
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let code = closeCode.rawValue
        let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        queue.async { [self] in
            guard !self.isRetired,
                  let conn = self.connection(for: webSocketTask) else { return }
            let disposition = GeminiLiveProtocol.classifyClose(code: code, reason: reasonText)
            let summary = reasonText.isEmpty ? "WS \(code)" : "WS \(code): \(reasonText)"
            self.handleConnectionClose(conn, summary: summary, disposition: disposition)
        }
    }

    private func connection(for task: URLSessionWebSocketTask) -> Connection? {
        if active?.task === task { return active }
        if idleCandidate?.task === task { return idleCandidate }
        if draining?.old.task === task { return draining?.old }
        return nil
    }

    private func handleSocketFailure(conn: Connection, task: URLSessionWebSocketTask, error: Error) {
        guard conn.task === task, !conn.isCancelled else { return }
        let code = task.closeCode.rawValue
        let reasonText = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if code != 0 {
            let disposition = GeminiLiveProtocol.classifyClose(code: code, reason: reasonText)
            let summary = reasonText.isEmpty ? "WS \(code)" : "WS \(code): \(reasonText)"
            handleConnectionClose(conn, summary: summary, disposition: disposition)
            return
        }
        let httpStatus = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        if httpStatus == 401 {
            handleConnectionClose(conn, summary: "HTTP 401 Unauthorized", disposition: .authInvalid)
        } else if httpStatus == 429 {
            handleConnectionClose(conn, summary: "HTTP 429 Too Many Requests", disposition: .transient)
        } else if httpStatus == 403 || httpStatus == 400 || httpStatus == 404 {
            handleConnectionClose(conn, summary: "HTTP \(httpStatus)", disposition: .fatal)
        } else {
            handleConnectionClose(conn, summary: error.localizedDescription, disposition: .transient)
        }
    }

    private func handleConnectionClose(
        _ conn: Connection,
        summary: String,
        disposition: GeminiLiveProtocol.CloseDisposition
    ) {
        let safeSummary = sanitizeError(summary)
        if conn === draining?.old {
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] draining gemini socket closed (\(safeSummary)); completing handover"
            )
            completeDrainingHandover(cutoff: segments.isOpen, reason: "old socket closed")
        } else if conn === idleCandidate {
            abandonIdleCandidate(conn, reason: safeSummary)
        } else if conn === active {
            var effectiveDisposition = disposition
            if rotation != nil, Self.isSessionTimeLimitError(safeSummary) {
                effectiveDisposition = .transient
            }
            dropActive(conn, reason: safeSummary, disposition: effectiveDisposition)
        }
    }

    private func handle(_ data: Data, on conn: Connection) {
        guard !conn.isCancelled else { return }
        let message = GeminiLiveProtocol.decodeServerMessage(data)
        switch message {
        case .setupComplete:
            conn.handshakeTimer?.cancel()
            conn.handshakeTimer = nil
            conn.isStarted = true
            if conn === idleCandidate {
                completeIdleReset(candidate: conn)
                return
            }
            guard conn === active else { return }
            everStarted = true
            reconnectAttempts = 0
            if draining == nil {
                segments.resetStream(conn.sessionID)
                if !conn.plannedRotation {
                    emit(.streamStarted(conn.sessionID))
                }
                pump()
                emit(.sessionReady)
                resolveReady(true)
            } else {
                // Defer `.sessionReady` and `resetStream` until old-socket drain finishes.
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] gemini replacement socket ready during handover"
                )
                pump()
                resolveReady(true)
            }

        case .serverContent(let content):
            if content.strippedControlMarker {
                BridgeLog.socket.notice("[\(self.diagnosticLabel)] gemini stripped [catch-up> control token")
            }
            if conn === draining?.old {
                let outcome = apply(content, streamID: conn.sessionID)
                if outcome.completionOutput {
                    conn.lastOutputAt = ContinuousClock.now
                    draining?.sawActivity = true
                    draining?.idleSilenceTicks = 0
                } else if outcome.anyActivity {
                    draining?.idleSilenceTicks = 0
                }
            } else if conn === active {
                // Record reception-time facts once on arrival regardless of buffering.
                let outcome: ContentActivity
                if draining != nil {
                    let hadVoiceAudio = content.audioChunks.contains {
                        SilenceGate.peak(of: $0) > Int(OutputAudioGate.threshold)
                    }
                    outcome = contentActivity(content, hadVoiceAudio: hadVoiceAudio)
                } else {
                    outcome = apply(content, streamID: conn.sessionID)
                }
                if outcome.hadVoiceAudio {
                    conn.hasProducedVoice = true
                    conn.idleResetAttempted = false
                }
                if outcome.anyActivity {
                    authRetryAttempted = false
                    cancelIdleReset(reason: "active session received content")
                    if finishState != nil {
                        finishState?.idleSilenceTicks = 0
                    }
                }
                if outcome.completionOutput {
                    conn.lastOutputAt = ContinuousClock.now
                    lastHandoverLossAt = nil
                    if finishState != nil {
                        finishState?.sawActivity = true
                        finishState?.idleSilenceTicks = 0
                    }
                } else if outcome.hasInputText {
                    conn.lastSourceTextAt = ContinuousClock.now
                }
                if draining != nil {
                    draining?.appendHeld(content, streamID: conn.sessionID)
                    if (draining?.totalHeldAudioBytes ?? 0) >= Self.maxHeldHandoverAudioBytes {
                        completeDrainingHandover(cutoff: true, reason: "held audio cap")
                    }
                } else if rotation != nil {
                    rotateIfReady()
                } else {
                    evaluateIdleReset()
                }
            }

        case .goAway(let timeLeft):
            guard !isRetired else { return }
            let now = ContinuousClock.now
            let remaining = max(0, timeLeft)
            let safetyMargin = min(1.0, remaining * 0.1)
            let drainEnd = now + .seconds(max(0, remaining - safetyMargin))

            if conn === draining?.old {
                BridgeLog.socket.notice(
                    "[\(self.diagnosticLabel)] draining gemini socket received GoAway "
                        + "(timeLeft=\(String(format: "%.1f", timeLeft))s)"
                )
                if let existing = draining?.deadline {
                    draining?.deadline = min(existing, drainEnd)
                }
                if let updated = draining?.deadline, now >= updated {
                    completeDrainingHandover(cutoff: true, reason: "tightened GoAway deadline")
                }
                return
            }

            if conn === idleCandidate {
                abandonIdleCandidate(conn, reason: "candidate received GoAway")
                return
            }
            guard conn === active, !isFinishing else { return }
            cancelIdleReset(reason: "GoAway received")
            BridgeLog.socket.notice(
                "[\(self.diagnosticLabel)] gemini GoAway received (timeLeft=\(String(format: "%.1f", timeLeft))s)"
            )
            let drainReserve = finishDrainMaxSeconds + safetyMargin
            let cutover = now + .seconds(max(0, remaining - drainReserve))
            if let existing = rotation {
                rotation = RotationState(
                    cutoverDeadline: min(existing.cutoverDeadline, cutover),
                    drainDeadline: min(existing.drainDeadline, drainEnd)
                )
            } else {
                rotation = RotationState(cutoverDeadline: cutover, drainDeadline: drainEnd)
            }
            rotateIfReady()

        case .error(let msg):
            handleConnectionClose(conn, summary: msg, disposition: .fatal)

        case .ignored:
            break
        }
    }

    private struct ContentActivity {
        let anyActivity: Bool
        /// True only when the mode's actual output has arrived (translation text or
        /// voice audio in translate mode; source transcript in transcribe mode).
        let completionOutput: Bool
        let hadVoiceAudio: Bool
        let hasInputText: Bool
    }

    private func contentActivity(
        _ content: GeminiLiveProtocol.ServerContent,
        hadVoiceAudio: Bool
    ) -> ContentActivity {
        let hasInput = !(content.inputText ?? "").allSatisfy(\.isWhitespace)
        let hasOutput = !(content.outputText ?? "").allSatisfy(\.isWhitespace)
        let anyActivity = hadVoiceAudio || hasInput || hasOutput
        let completionOutput = config.targetLanguage != nil
            ? ((config.wantsAudio && hadVoiceAudio) || hasOutput)
            : hasInput
        return ContentActivity(
            anyActivity: anyActivity,
            completionOutput: completionOutput,
            hadVoiceAudio: hadVoiceAudio,
            hasInputText: hasInput
        )
    }

    @discardableResult
    private func apply(_ content: GeminiLiveProtocol.ServerContent, streamID: String) -> ContentActivity {
        var sampleCount = 0
        var hadVoiceAudio = false

        for rawChunk in content.audioChunks {
            sampleCount += rawChunk.count / MemoryLayout<Int16>.size
            let gated = audioGate.process(rawChunk)
            if gated.hadVoiceAudio { hadVoiceAudio = true }
            emitAudioActions(gated.actions, closeStatus: "completed", streamID: streamID)
        }

        let segmentEvents = segments.accept(
            inputText: content.inputText,
            outputText: content.outputText,
            hadVoiceAudio: hadVoiceAudio,
            sampleCount: sampleCount
        )
        for event in segmentEvents {
            emit(event)
        }
        return contentActivity(content, hadVoiceAudio: hadVoiceAudio)
    }

    private func flushOpenAudioAndSegments(status: String, streamID: String?) {
        let effectiveStreamID = streamID ?? active?.sessionID ?? ""
        emitAudioActions(audioGate.closeIfActive(), closeStatus: status, streamID: effectiveStreamID)
        for event in segments.closeOpen(status: status) {
            emit(event)
        }
    }

    private func emitAudioActions(_ actions: [OutputAudioGate.Action], closeStatus: String, streamID: String) {
        guard config.targetLanguage != nil, config.wantsAudio else { return }
        for action in actions {
            switch action {
            case .opened(let id):
                emitAudioEvent(.responseOpened, responseID: id, streamID: streamID)
            case .audio(let id, let pcm):
                emitAudioEvent(.audio(pcm), responseID: id, streamID: streamID)
            case .closed(let id):
                emitAudioEvent(.audioComplete, responseID: id, streamID: streamID)
                emitAudioEvent(.responseFinished(closeStatus), responseID: id, streamID: streamID)
            }
        }
    }

    private func emit(_ event: TranslationEvent) {
        onEvent?(event)
    }

    private func emitAudioEvent(_ event: TranslationEvent, responseID: String, streamID: String) {
        let identity = TranslationEvent.Identity(
            streamID: streamID,
            itemID: nil,
            responseID: responseID
        )
        onEvent?(.identified(identity, event))
    }
}
