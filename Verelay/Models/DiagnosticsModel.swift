import AVFoundation
import Accelerate
import Foundation
import Observation
import Synchronization

/// Backs the debug panel, which replaces the old CLI's `status`, `levels`,
/// `clean` and `translate-file` commands.
///
/// These exist so the capture chain can be checked without placing a real call,
/// and so `samples/*.wav` stays usable as a fixed regression input.
@MainActor
@Observable
final class DiagnosticsModel {
    /// What the last process check found. Structured rather than
    /// preformatted, so the view can label the fields in the current
    /// interface language instead of re-rendering the model's text.
    enum ProcessReport: Equatable, Sendable {
        case notChecked
        case noCall
        case found(bundleID: String, pid: Int64, input: Bool, output: Bool, active: Bool)
    }

    /// One line of a `translate-file` run. The source and translation are
    /// service output and stay verbatim; the label in front of them is the
    /// app's, so it carries a key.
    struct FileLine: Identifiable, Equatable, Sendable {
        let id = UUID()
        let kind: Kind
        let text: String

        enum Kind: String, Equatable, Sendable {
            case status
            case source = "diagnostics.file.source"
            case translation = "diagnostics.file.translation"
        }

        @MainActor
        var display: String {
            switch kind {
            case .status: return text
            case .source, .translation:
                return "\(t(kind.rawValue))  \(text)"
            }
        }

        var isError: Bool {
            kind == .status && isErrorStatus
        }

        private let isErrorStatus: Bool

        init(kind: Kind, text: String, isError: Bool = false) {
            self.kind = kind
            self.text = text
            self.isErrorStatus = isError
        }
    }

    private(set) var processReport: ProcessReport = .notChecked
    private(set) var downlinkPeak: Float = 0
    private(set) var uplinkPeak: Float = 0
    private(set) var isMetering = false
    private(set) var didSweep = false

    /// Transcript of a `translate-file` run, newest last.
    private(set) var fileLines: [FileLine] = []
    private(set) var isStreamingFile = false

    private var downlinkTap: DownlinkTap?
    private var uplinkCapture: UplinkCapture?
    /// Whether a running session currently holds the microphone.
    private var sessionOwnsInput = false
    /// Kept so the meter can reopen the same device when the session releases
    /// it, without the view having to hand it over a second time.
    private var meterInputDevice: AudioInputDevice?
    private let meter = Meter()
    private var meterTimer: Timer?
    @ObservationIgnored private var fileGeneration: UInt64 = 0
    @ObservationIgnored private var fileTask: Task<Void, Never>?
    @ObservationIgnored private var fileClient: (any LiveTranslationSession)?
    @ObservationIgnored private var pendingFileAccessRelease: (@Sendable () -> Void)?
    #if DEBUG
    @ObservationIgnored var loadCredentialsForTesting: (@Sendable (TranslationProvider) async -> CredentialStore.ForProvider)?
    @ObservationIgnored var makeSessionForTesting: (@Sendable (CredentialStore.ForProvider) -> any LiveTranslationSession)?
    @ObservationIgnored var acquireFileAccessForTesting: (@Sendable (URL) -> (@Sendable () -> Void)?)?
    #endif

    isolated deinit {
        cancelFileStream()
    }

    /// Peak levels written from the audio threads, drained on a timer.
    private nonisolated final class Meter: @unchecked Sendable {
        private let downlink = Atomic<UInt32>(0)
        private let uplink = Atomic<UInt32>(0)

        func record(downlink value: Float) {
            record(value, into: downlink)
        }
        func record(uplink value: Float) {
            record(value, into: uplink)
        }
        /// Returns the peaks since the last call and resets them.
        func drain() -> (Float, Float) {
            (
                Float(bitPattern: downlink.exchange(
                    0, ordering: .acquiringAndReleasing
                )),
                Float(bitPattern: uplink.exchange(
                    0, ordering: .acquiringAndReleasing
                ))
            )
        }

        private func record(
            _ value: Float,
            into peak: borrowing Atomic<UInt32>
        ) {
            let desired = max(0, value).bitPattern
            var current = peak.load(ordering: .relaxed)
            while desired > current {
                let result = peak.compareExchange(
                    expected: current,
                    desired: desired,
                    ordering: .relaxed
                )
                if result.exchanged { return }
                current = result.original
            }
        }
    }

    // MARK: - status

    func refreshProcessReport(sourceBundleID: String = callAudioBundleID) {
        guard let process = CallMonitor.findAudioProcess(bundleID: sourceBundleID) else {
            processReport = .noCall
            return
        }
        processReport = .found(
            bundleID: sourceBundleID,
            pid: Int64(process.pid),
            input: process.isRunningInput,
            output: process.isRunningOutput,
            active: process.isActive
        )
    }

    // MARK: - levels

    /// Opens the microphone as well, so this is the one panel action that
    /// triggers the microphone permission prompt.
    ///
    /// `sessionOwnsInput` is the running session's claim on the microphone.
    /// The meter would open its own `UplinkCapture` on the same device. When
    /// capture ran on `AVAudioEngine`, two engines on one input contended for
    /// the AUHAL and one of them got no buffers; HAL IOProcs can share a
    /// device, but the session still wins: it is the feature, the meter is a
    /// probe, and a second proc is one more realtime callback on its device.
    func startMetering(
        sourceBundleID: String = callAudioBundleID,
        inputDevice: AudioInputDevice? = nil,
        sessionOwnsInput: Bool = false
    ) {
        guard !isMetering else { return }
        isMetering = true
        self.sessionOwnsInput = sessionOwnsInput

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.drainMeter() }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer

        // The microphone meter is useful without a call, so it must not be
        // coupled to the source app. The app tap follows bundle IDs, so it is
        // opened once and reads silence until the app plays.
        meterInputDevice = inputDevice
        if sessionOwnsInput {
            BridgeLog.audio.notice(
                "microphone meter deferred: the running session holds the input device"
            )
        } else {
            startUplinkMeter(device: inputDevice)
        }

        let tap = DownlinkTap()
        tap.onBuffer = { [meter] buffer in meter.record(downlink: buffer.peak) }
        do {
            try tap.start(bundleIDs: AudioSourceApplication.tapBundleIDs(for: sourceBundleID))
            downlinkTap = tap
        } catch {
            BridgeLog.tap.error("diagnostic downlink tap did not start: \("\(error)")")
        }
    }

    func stopMetering() {
        guard isMetering else { return }
        meterTimer?.invalidate()
        meterTimer = nil
        downlinkTap?.stop()
        downlinkTap = nil
        uplinkCapture?.stop()
        uplinkCapture = nil
        isMetering = false
        sessionOwnsInput = false
        meterInputDevice = nil
        downlinkPeak = 0
        uplinkPeak = 0
    }

    /// Follows the session's claim on the microphone while the meter is up.
    ///
    /// Called when a session starts or stops with the panel already open: the
    /// meter yields the input device on the way in and takes it back on the
    /// way out, so the two never hold it at once. The downlink tap is
    /// untouched — a process tap is not exclusive, and the session's own tap
    /// coexists with it.
    func setSessionOwnsInput(_ owns: Bool) {
        guard isMetering, owns != sessionOwnsInput else { return }
        sessionOwnsInput = owns
        if owns {
            uplinkCapture?.stop()
            uplinkCapture = nil
            uplinkPeak = 0
            BridgeLog.audio.notice(
                "microphone meter released the input device to the session"
            )
        } else {
            startUplinkMeter(device: meterInputDevice)
        }
    }

    private func startUplinkMeter(device: AudioInputDevice?) {
        switch AudioCapturePermission.current {
        case .granted:
            openUplinkMeter(device: device)
        case .undetermined:
            AudioCapturePermission.request { [weak self] granted in
                BridgeLog.tap.notice(
                    "microphone requestAccess returned \(granted); status now \(AudioCapturePermission.rawDescription)"
                )
                guard granted else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.isMetering else { return }
                    self.openUplinkMeter(device: device)
                }
            }
        case .denied:
            BridgeLog.tap.error(
                "microphone meter unavailable: permission status is \(AudioCapturePermission.rawDescription)"
            )
        }
    }

    private func openUplinkMeter(device: AudioInputDevice?) {
        guard uplinkCapture == nil, !sessionOwnsInput else { return }
        let capture = UplinkCapture()
        capture.onBuffer = { [meter] buffer in meter.record(uplink: buffer.peak) }
        do {
            try capture.start(device: device)
            uplinkCapture = capture
            BridgeLog.audio.notice("microphone meter running")
        } catch {
            BridgeLog.audio.error("microphone meter did not start: \("\(error)")")
        }
    }

    private func drainMeter() {
        let (downlink, uplink) = meter.drain()
        // Decay rather than snapping to zero, so a silent frame does not make
        // the meter flicker.
        let nextDownlink = Self.decayed(downlinkPeak, toward: downlink)
        let nextUplink = Self.decayed(uplinkPeak, toward: uplink)
        // Written only on change: every write invalidates the meter, and a
        // silent line would otherwise redraw it ten times a second forever as
        // the decay approached zero without reaching it.
        if nextDownlink != downlinkPeak { downlinkPeak = nextDownlink }
        if nextUplink != uplinkPeak { uplinkPeak = nextUplink }
    }

    /// Below −60 dBFS the bar is already empty, so the decay stops there.
    private static func decayed(_ current: Float, toward peak: Float) -> Float {
        let next = max(peak, current * 0.6)
        return next < 0.001 ? 0 : next
    }

    // MARK: - clean

    func sweepStaleAggregates() {
        DownlinkTap.sweepStaleAggregates()
        didSweep = true
    }

    // MARK: - translate-file

    /// Streams a WAV through the translation service at wall-clock speed, the
    /// offline path that avoids having to place a call to test a change.
    func streamFile(at url: URL, using model: SubtitleModel) {
        guard !isStreamingFile else { return }
        // Taken now: the settings may change while the keychain answers.
        let provider = model.provider, region = model.region
        let source = model.theirLanguage, target = model.myLanguage
        let phrases = model.glossary
        fileGeneration &+= 1
        let generation = fileGeneration
        // Acquired synchronously before `.fileImporter`'s completion returns;
        // owned by the model until reading begins so cancelling during
        // credential lookup or handshake releases it immediately.
        pendingFileAccessRelease = acquireFileAccess(for: url)
        fileLines = [FileLine(
            kind: .status,
            text: t("diagnostics.file.start", url.lastPathComponent,
                    Language.named(target)?.endonym ?? target)
        )]
        isStreamingFile = true

        #if DEBUG
        let loadCredentials = loadCredentialsForTesting
        let makeSession = makeSessionForTesting
        #else
        let loadCredentials: (@Sendable (TranslationProvider) async -> CredentialStore.ForProvider)? = nil
        let makeSession: (@Sendable (CredentialStore.ForProvider) -> any LiveTranslationSession)? = nil
        #endif
        // Use one ordered delivery path. Closing the writer rejects late
        // callbacks, but the last translation already queued by finish()
        // must be visible before the panel announces that it is idle.
        let (events, writer) = AsyncStream<TranslationEvent>.makeStream()
        Task { [weak self] in
            for await event in events {
                guard let self, self.fileGeneration == generation else { return }
                self.appendFileEvent(event)
            }
            self?.completeFileStream(generation: generation)
        }
        fileTask = Task { [weak self] in
            defer { writer.finish() }

            // The keychain may stop to ask the user, and Vertex reads a file.
            let loaded: (CredentialStore.ForProvider, String?)
            if let loadCredentials {
                let credentials = await loadCredentials(provider)
                loaded = (credentials, credentials.validationErrorKey)
            } else {
                loaded = await Task.detached(priority: .userInitiated) {
                    let credentials = CredentialStore.load(for: provider)
                    return (credentials, credentials.validationErrorKey)
                }.value
            }
            guard !Task.isCancelled, self?.fileGeneration == generation else { return }
            if let errorKey = loaded.1 {
                BridgeLog.socket.error("[diagnostics-file] rejected \(provider.rawValue) credentials: \(errorKey)")
                self?.fileLines = [FileLine(kind: .status, text: t(errorKey), isError: true)]
                return
            }

            guard let client = self?.beginFileSession(
                generation: generation,
                credentials: loaded.0,
                region: region,
                source: source,
                target: target,
                phrases: phrases,
                events: writer,
                makeSession: makeSession
            ) else { return }

            // Fail on a bad key here rather than after pacing out the whole
            // file into a socket that was never alive.
            let ready = await client.waitUntilReady()
            guard !Task.isCancelled, self?.fileGeneration == generation else { return }
            guard ready else {
                BridgeLog.socket.error("[diagnostics-file] session failed to become ready (generation=\(generation))")
                self?.fileLines.append(FileLine(
                    kind: .status, text: t("diagnostics.file.sessionFailed"), isError: true
                ))
                client.close()
                return
            }

            let releaseAccess = self?.takePendingFileAccess(generation: generation)
            do {
                try await Self.stream(url: url, into: client, releaseAccess: releaseAccess)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self?.fileGeneration == generation else { return }
                BridgeLog.socket.error("[diagnostics-file] read failed (generation=\(generation)): \("\(error)")")
                self?.fileLines.append(FileLine(
                    kind: .status, text: t("diagnostics.file.readFailed", "\(error)"), isError: true
                ))
            }

            guard !Task.isCancelled, self?.fileGeneration == generation else { return }
            guard !client.isFailed else {
                client.close()
                return
            }
            // The service drops the last utterance unless the session is
            // closed properly.
            await client.finish()
        }
    }

    func cancelFileStream() {
        fileGeneration &+= 1
        isStreamingFile = false
        let task = fileTask
        let client = fileClient
        let releaseAccess = pendingFileAccessRelease
        fileTask = nil
        fileClient = nil
        pendingFileAccessRelease = nil
        releaseAccess?()
        guard task != nil || client != nil else { return }
        BridgeLog.socket.notice("[diagnostics-file] cancelled")
        task?.cancel()
        client?.close()
    }

    private func beginFileSession(
        generation: UInt64,
        credentials: CredentialStore.ForProvider,
        region: QwenTranslationClient.Config.Region,
        source: String,
        target: String,
        phrases: [String: String],
        events: AsyncStream<TranslationEvent>.Continuation,
        makeSession: (@Sendable (CredentialStore.ForProvider) -> any LiveTranslationSession)? = nil
    ) -> (any LiveTranslationSession)? {
        guard fileGeneration == generation else { return nil }
        let client = makeSession?(credentials) ?? TranslationProvider.makeSession(
            credentials: credentials,
            region: region,
            sourceLanguage: source,
            targetLanguage: target,
            wantsAudio: false,
            phrases: phrases,
            diagnosticLabel: "diagnostics-file"
        )
        // Install once. Never replace a callback while the socket is delivering.
        client.onEvent = { event in events.yield(event) }
        fileClient = client
        client.connect()
        return client
    }

    private func takePendingFileAccess(generation: UInt64) -> (@Sendable () -> Void)? {
        guard fileGeneration == generation else { return nil }
        let release = pendingFileAccessRelease
        pendingFileAccessRelease = nil
        return release
    }

    private func completeFileStream(generation: UInt64) {
        guard fileGeneration == generation else { return }
        fileTask = nil
        fileClient = nil
        let releaseAccess = pendingFileAccessRelease
        pendingFileAccessRelease = nil
        releaseAccess?()
        isStreamingFile = false
    }

    private func acquireFileAccess(for url: URL) -> (@Sendable () -> Void)? {
        #if DEBUG
        if let acquire = acquireFileAccessForTesting {
            return acquire(url)
        }
        #endif
        guard url.startAccessingSecurityScopedResource() else { return nil }
        return { url.stopAccessingSecurityScopedResource() }
    }

    private func appendFileEvent(_ event: TranslationEvent) {
        switch event.payload {
        case .transcriptComplete(let text):
            if !text.isEmpty { fileLines.append(FileLine(kind: .source, text: text)) }
        case .translationComplete(let text):
            if !text.isEmpty {
                fileLines.append(FileLine(kind: .translation, text: text))
            }
        case .failed(let message):
            fileLines.append(FileLine(kind: .status,
                                      text: t("diagnostics.file.error", message),
                                      isError: true))
        case .finished:
            fileLines.append(FileLine(kind: .status,
                                      text: t("diagnostics.file.finished")))
        default:
            break
        }
    }

    @concurrent private nonisolated static func stream(
        url: URL,
        into client: any LiveTranslationSession,
        releaseAccess: (@Sendable () -> Void)?
    ) async throws {
        defer { releaseAccess?() }
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: url)
        let resampler = try Resampler(sourceFormat: file.processingFormat)

        let framesPerChunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: framesPerChunk
        ) else {
            throw CallAudioError("cannot allocate read buffer")
        }

        // Driven by frame count: reading past the end throws eofErr rather
        // than returning an empty buffer.
        while file.framePosition < file.length {
            try Task.checkCancellation()
            if client.isFailed { break }
            let remaining = file.length - file.framePosition
            let toRead = AVAudioFrameCount(min(Int64(framesPerChunk), remaining))
            try file.read(into: buffer, frameCount: toRead)
            guard buffer.frameLength > 0 else { break }
            let pcm = try resampler.convert(buffer)
            try Task.checkCancellation()
            if client.isFailed { break }
            client.sendAudio(pcm)
            // 100 ms per chunk, matching the service's expected input rate.
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
