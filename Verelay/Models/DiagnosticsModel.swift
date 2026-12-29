import AVFoundation
import CoreAudio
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
        var text: String

        enum Kind: String, Hashable, Sendable {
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
    private(set) var missingMeterInput = false
    @ObservationIgnored private var meterGeneration: UInt64 = 0
    private(set) var didSweep = false

    /// Transcript of a `translate-file` run, newest last.
    private(set) var fileLines: [FileLine] = []
    private(set) var isStreamingFile = false
    private struct FileItem: Hashable {
        let stream: String
        let item: String
        let kind: FileLine.Kind
    }
    @ObservationIgnored private var fileItemIndices: [FileItem: Int] = [:]

    @ObservationIgnored private let meterBackend: MeterBackend
    @ObservationIgnored private let mic = MeterChannel(label: "microphone")
    @ObservationIgnored private let tap = MeterChannel(label: "downlink")
    @ObservationIgnored private var stopWatchingInput: MeterBackend.Stop?
    @ObservationIgnored private var sessionOwnsInput = false
    @ObservationIgnored private var meterInputUID = ""
    @ObservationIgnored private var meterSourceID = ""
    @ObservationIgnored private var requestingInput = false
    @ObservationIgnored private var downlinkMeter = Meter()
    @ObservationIgnored private var uplinkMeter = Meter()
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var reachedFileEnd = false
    @ObservationIgnored private var fileGeneration: UInt64 = 0
    @ObservationIgnored private var fileTask: Task<Void, Never>?
    @ObservationIgnored private var fileClient: (any LiveTranslationSession)?
    @ObservationIgnored private var pendingFileAccessRelease: (@Sendable () -> Void)?
    #if DEBUG
    @ObservationIgnored var loadCredentialsForTesting: (@Sendable (TranslationProvider) async -> CredentialStore.ForProvider)?
    @ObservationIgnored var makeSessionForTesting: (@Sendable (CredentialStore.ForProvider) -> any LiveTranslationSession)?
    @ObservationIgnored var acquireFileAccessForTesting: (@Sendable (URL) -> (@Sendable () -> Void)?)?
    #endif

    init(meterBackend: MeterBackend = .live) {
        self.meterBackend = meterBackend
    }

    isolated deinit {
        stopMetering()
        cancelFileStream()
    }

    /// A missing input is never passed to the capture API. Its nil device
    /// argument would mean "use the system default".
    nonisolated struct MeterBackend: Sendable {
        typealias Stop = @Sendable () -> Void
        typealias Record = @Sendable (Float) -> Void
        let watchInput: @Sendable (String, @escaping @Sendable (AudioInputDevice?) -> Void) -> Stop
        let permission: @Sendable () -> AudioCapturePermission.State
        let request: @Sendable (@escaping @Sendable (Bool) -> Void) -> Void
        let openInput: @Sendable (AudioInputDevice, @escaping Record) throws -> Stop
        let openTap: @Sendable (String, @escaping Record) throws -> Stop

        static let live = MeterBackend(
            watchInput: { uid, report in
                let watcher = AudioRouteWatcher()
                watcher.observe {
                    AudioRouteSnapshot.resolve(inputUID: uid, remoteUID: nil, localUID: nil)
                } onChange: { report($0.input) }
                return { watcher.stop() }
            },
            permission: { AudioCapturePermission.current },
            request: { AudioCapturePermission.request($0) },
            openInput: { device, record in
                // A device ID can be recycled between a route notification
                // and starting IO. Never follow it to a different microphone.
                guard let uid = device.uid,
                      AudioObject.string(device.id, kAudioDevicePropertyDeviceUID) == uid else {
                    throw CallAudioError("selected meter input changed before opening")
                }
                let capture = UplinkCapture()
                capture.onBuffer = { record($0.peak) }
                try capture.start(device: device)
                return { capture.stop() }
            },
            openTap: { source, record in
                let tap = DownlinkTap()
                tap.onBuffer = { record($0.peak) }
                try tap.start(bundleIDs: AudioSourceApplication.tapBundleIDs(for: source))
                return { tap.stop() }
            }
        )
    }

    /// Serial HAL lifecycle for each direction. Stop and reselection also
    /// invalidate starts queued behind a slow hardware operation.
    private nonisolated final class MeterChannel: @unchecked Sendable {
        private let queue: DispatchQueue
        private let generation = Atomic<UInt64>(0)
        private var close: MeterBackend.Stop?

        init(label: String) {
            queue = DispatchQueue(label: "com.ikuyu.verelay.meter." + label, qos: .userInitiated)
        }

        func replace(_ open: (@Sendable () throws -> MeterBackend.Stop)? = nil) {
            let token = generation.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
            queue.async { [self] in
                close?()
                close = nil
                guard let open, token == generation.load(ordering: .acquiring) else { return }
                do {
                    close = try open()
                } catch {
                    BridgeLog.audio.error("\(queue.label) did not start: \(error)")
                }
            }
        }
    }

    /// The realtime callback retains just its own peak slot. Rotating the
    /// slot on a route change prevents delayed callbacks repopulating it.
    private nonisolated final class Meter: Sendable {
        private let peak = Atomic<UInt32>(0)

        func drain() -> Float {
            Float(bitPattern: peak.exchange(0, ordering: .acquiringAndReleasing))
        }

        func record(_ value: Float) {
            let desired = max(0, value).bitPattern
            var current = peak.load(ordering: .relaxed)
            while desired > current {
                let result = peak.compareExchange(expected: current, desired: desired, ordering: .relaxed)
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

    /// The session has priority over the diagnostic probe. Continue metering
    /// the independent process tap when the microphone is busy or missing.
    func startMetering(
        sourceBundleID: String = callAudioBundleID,
        inputDeviceUID: String = "",
        sessionOwnsInput: Bool = false
    ) {
        guard !isMetering else { return }
        isMetering = true
        meterInputUID = inputDeviceUID
        meterSourceID = sourceBundleID
        self.sessionOwnsInput = sessionOwnsInput
        watchMeterInput()
        startMeterTap()

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.drainMeter() }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    func stopMetering() {
        guard isMetering else { return }
        isMetering = false
        meterGeneration &+= 1
        meterTimer?.invalidate()
        meterTimer = nil
        stopWatchingInput?()
        stopWatchingInput = nil
        mic.replace()
        tap.replace()
        missingMeterInput = false
        downlinkPeak = 0
        uplinkPeak = 0
    }

    func updateMetering(sourceBundleID: String, inputDeviceUID: String, sessionOwnsInput: Bool) {
        guard isMetering else { return }
        if meterSourceID != sourceBundleID {
            meterSourceID = sourceBundleID
            startMeterTap()
        }
        if meterInputUID != inputDeviceUID || self.sessionOwnsInput != sessionOwnsInput {
            meterInputUID = inputDeviceUID
            self.sessionOwnsInput = sessionOwnsInput
            watchMeterInput()
        }
    }

    private func startMeterTap() {
        downlinkPeak = 0
        downlinkMeter = Meter()
        tap.replace { [meterBackend, meterSourceID, downlinkMeter] in
            try meterBackend.openTap(meterSourceID) { downlinkMeter.record($0) }
        }
    }

    private func watchMeterInput() {
        meterGeneration &+= 1
        let generation = meterGeneration
        stopWatchingInput?()
        mic.replace()
        uplinkPeak = 0
        uplinkMeter = Meter()
        missingMeterInput = false
        requestingInput = false
        stopWatchingInput = meterBackend.watchInput(meterInputUID) { [weak self] device in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isMetering, self.meterGeneration == generation else { return }
                self.applyMeterInput(device)
            }
        }
    }

    private func applyMeterInput(_ candidate: AudioInputDevice?) {
        // A nonempty UID must resolve to exactly that device, including
        // after a permission prompt, hotplug or the session releasing it.
        let device = meterInputUID.isEmpty || candidate?.uid == meterInputUID ? candidate : nil
        missingMeterInput = AudioRoutePolicy.missingExplicitInput(uid: meterInputUID, resolved: device)
        uplinkPeak = 0
        uplinkMeter = Meter()
        guard !sessionOwnsInput, let device else { mic.replace(); return }
        switch meterBackend.permission() {
        case .granted:
            mic.replace { [meterBackend, uplinkMeter] in
                try meterBackend.openInput(device) { uplinkMeter.record($0) }
            }
        case .undetermined:
            mic.replace()
            guard !requestingInput else { return }
            requestingInput = true
            let generation = meterGeneration
            meterBackend.request { [weak self] granted in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isMetering, self.meterGeneration == generation else { return }
                    self.requestingInput = false
                    // The original AudioDeviceID may no longer belong to the
                    // user-selected device. Resolve again under the same UID.
                    if granted { self.watchMeterInput() }
                }
            }
        case .denied:
            mic.replace()
            BridgeLog.audio.error("microphone meter unavailable: permission denied")
        }
    }

    func drainMeter() {
        let downlink = downlinkMeter.drain(), uplink = uplinkMeter.drain()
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
        fileItemIndices.removeAll()
        reachedFileEnd = false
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
            var finished = false
            for await event in events {
                guard let self, self.fileGeneration == generation else { return }
                if case .finished = event.payload { finished = true }
                else { self.appendFileEvent(event) }
            }
            self?.completeFileStream(generation: generation, finished: finished)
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
                let complete = try await Self.stream(url: url, into: client, releaseAccess: releaseAccess)
                guard !Task.isCancelled, self?.fileGeneration == generation else { return }
                self?.reachedFileEnd = complete
                guard complete else { client.close(); return }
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

    private func completeFileStream(generation: UInt64, finished: Bool) {
        guard fileGeneration == generation else { return }
        // A reconnecting client may report isFailed before emitting any
        // terminal event. Never silently stop or claim a truncated file ended.
        if !fileLines.contains(where: \.isError) {
            let complete = reachedFileEnd && finished
            fileLines.append(FileLine(
                kind: .status,
                text: t(complete ? "diagnostics.file.finished" : "diagnostics.file.incomplete"),
                isError: !complete
            ))
        }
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
        func store(_ kind: FileLine.Kind, _ text: String) {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            if case .identified(let identity, _) = event, let item = identity.itemID {
                let key = FileItem(stream: identity.streamID, item: item, kind: kind)
                if let index = fileItemIndices[key] {
                    fileLines[index].text = text
                    return
                }
                fileItemIndices[key] = fileLines.count
            }
            fileLines.append(FileLine(kind: kind, text: text))
        }
        switch event.payload {
        case .transcriptComplete(let text): store(.source, text)
        case .translationComplete(let text): store(.translation, text)
        case .failed(let message):
            fileLines.append(FileLine(kind: .status,
                                      text: t("diagnostics.file.error", message),
                                      isError: true))
        default:
            break
        }
    }

    @concurrent private nonisolated static func stream(
        url: URL,
        into client: any LiveTranslationSession,
        releaseAccess: (@Sendable () -> Void)?
    ) async throws -> Bool {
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
            if client.isFailed { return false }
            let remaining = file.length - file.framePosition
            let toRead = AVAudioFrameCount(min(Int64(framesPerChunk), remaining))
            try file.read(into: buffer, frameCount: toRead)
            guard buffer.frameLength > 0 else { return false }
            let pcm = try resampler.convert(buffer)
            try Task.checkCancellation()
            if client.isFailed { return false }
            client.sendAudio(pcm)
            // 100 ms per chunk, matching the service's expected input rate.
            try await Task.sleep(for: .milliseconds(100))
        }
        return true
    }
}
