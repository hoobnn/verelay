import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import Verelay

/// Controllable translation session that mirrors real client lifecycle:
/// `waitUntilReady` and `finish` suspend until either resolved or `close()`
/// wakes them, so tests can catch leaked sockets, stale callbacks, and
/// missing cancellation propagation.
private nonisolated final class StubFileSession: LiveTranslationSession, @unchecked Sendable {
    private struct State {
        var onEvent: (@Sendable (TranslationEvent) -> Void)?
        var ready = false
        var failed = false
        var closed = false
        var connected = false
        var finishCalls = 0
        var sentChunkCount = 0
        var peak = 0
        var readyWaiters: [CheckedContinuation<Bool, Never>] = []
        var finishWaiters: [CheckedContinuation<Bool, Never>] = []
        var onSendAudio: (@Sendable () -> Void)?
        var autoReady = true
        var autoFinish = true
    }

    private let state: Mutex<State>

    init(autoReady: Bool = true, autoFinish: Bool = true) {
        var initial = State()
        initial.autoReady = autoReady
        initial.autoFinish = autoFinish
        state = Mutex(initial)
    }

    var onEvent: (@Sendable (TranslationEvent) -> Void)? {
        get { state.withLock { $0.onEvent } }
        set { state.withLock { $0.onEvent = newValue } }
    }

    var isFailed: Bool { state.withLock { $0.failed } }
    var isClosed: Bool { state.withLock { $0.closed } }
    var isConnected: Bool { state.withLock { $0.connected } }
    var finishCallCount: Int { state.withLock { $0.finishCalls } }
    var peak: Int { state.withLock { $0.peak } }
    var sentChunkCount: Int { state.withLock { $0.sentChunkCount } }

    func setOnSendAudio(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.onSendAudio = handler }
    }

    /// The file worker calls sendAudio off the main actor. Run cancellation
    /// during that call without waiting for another cooperative pool thread.
    func onFirstSend(_ action: @escaping @MainActor @Sendable () -> Void) {
        setOnSendAudio { [weak self] in
            guard self?.sentChunkCount == 1 else { return }
            DispatchQueue.main.sync { action() }
        }
    }

    func connect() {
        let waiters: [CheckedContinuation<Bool, Never>] = state.withLock { state in
            state.connected = true
            guard state.autoReady, !state.closed else { return [] }
            state.ready = true
            let waiting = state.readyWaiters
            state.readyWaiters.removeAll()
            return waiting
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    func sendAudio(_ pcm: Data) {
        let handler = state.withLock { state -> (@Sendable () -> Void)? in
            state.sentChunkCount += 1
            state.peak = max(state.peak, Int(SilenceGate.peak(of: pcm)))
            return state.onSendAudio
        }
        handler?()
    }

    func waitUntilReady(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            let immediate: Bool? = state.withLock { state in
                if state.closed || state.failed { return false }
                if state.ready { return true }
                state.readyWaiters.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.resolveReady(false)
            }
        }
    }

    func finish() async {
        let shouldEmit: Bool = await withCheckedContinuation { continuation in
            let immediate: Bool? = state.withLock { state in
                state.finishCalls += 1
                if state.closed || state.failed { return false }
                if state.autoFinish { return true }
                state.finishWaiters.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return
            }
        }
        if shouldEmit {
            let callback = state.withLock { $0.onEvent }
            callback?(.finished)
        }
        close()
    }

    func close() {
        let waiters: ([CheckedContinuation<Bool, Never>], [CheckedContinuation<Bool, Never>]) = state.withLock { state in
            state.closed = true
            state.failed = true
            let ready = state.readyWaiters
            state.readyWaiters.removeAll()
            let finish = state.finishWaiters
            state.finishWaiters.removeAll()
            return (ready, finish)
        }
        for waiter in waiters.0 { waiter.resume(returning: false) }
        for waiter in waiters.1 { waiter.resume(returning: false) }
    }

    func fail(_ message: String) {
        state.withLock { $0.failed = true }
        emit(.failed(message))
    }

    func emit(_ event: TranslationEvent) {
        let callback = state.withLock { $0.onEvent }
        callback?(event)
    }

    func resolveReady(_ ready: Bool) {
        let waiters = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
            if ready { state.ready = true }
            let waiting = state.readyWaiters
            state.readyWaiters.removeAll()
            return waiting
        }
        for waiter in waiters { waiter.resume(returning: ready) }
    }
}

private func writeTemporaryWAV(seconds: Double) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "verelay-diagnostics-test-\(UUID().uuidString).wav")
    let sampleRate = 16_000.0
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
    let totalFrames = AVAudioFrameCount(sampleRate * seconds)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
    buffer.frameLength = totalFrames
    let samples = try #require(buffer.floatChannelData?[0])
    for index in 0..<Int(totalFrames) {
        samples[index] = 0.2 * sin(Float(index) * 2 * .pi * 440 / Float(sampleRate))
    }
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
    return url
}

@MainActor @Suite(.serialized)
struct DiagnosticsModelTests {
    private func waitUntilMain(
        timeout: Duration = .seconds(3),
        _ condition: () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if condition() { return true }
            do {
                try await clock.sleep(for: .milliseconds(10))
            } catch {
                return condition()
            }
        }
        return condition()
    }

    private func makeSubtitleModel() -> SubtitleModel {
        var created: SubtitleModel!
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.provider = .qwen
            model.myLanguage = "zh"
            model.theirLanguage = "en"
            created = model
        }
        return created
    }

    /// Cancelling while run #1 is stuck in `waitUntilReady()` must close
    /// client #1 immediately, drop stale callbacks from run #1, and never
    /// clear `isStreamingFile` for an immediately started run #2.
    @Test func cancellingDuringHandshakeStopsStreamWithoutPollutingNextRun() async throws {
        let file1 = try writeTemporaryWAV(seconds: 0.4)
        let file2 = try writeTemporaryWAV(seconds: 0.2)
        defer {
            try? FileManager.default.removeItem(at: file1)
            try? FileManager.default.removeItem(at: file2)
        }

        let session1 = StubFileSession(autoReady: false, autoFinish: false)
        let session2 = StubFileSession(autoReady: false, autoFinish: true)
        let createdCount = Mutex(0)

        let model = makeSubtitleModel()
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in
            .qwen(.init(apiKey: "key", workspaceID: "llm-valid"))
        }
        diagnostics.makeSessionForTesting = { _ in
            let index = createdCount.withLock { value -> Int in
                value += 1
                return value
            }
            return index == 1 ? session1 : session2
        }

        diagnostics.streamFile(at: file1, using: model)
        try #require(await waitUntil(timeout: .seconds(2)) { session1.isConnected })

        diagnostics.cancelFileStream()
        #expect(session1.isClosed)
        #expect(session1.finishCallCount == 0)

        diagnostics.streamFile(at: file2, using: model)
        #expect(diagnostics.isStreamingFile)

        // Keep the second stream active until we have injected the stale
        // callbacks, even when its entire WAV is shorter than a scheduling delay.
        try #require(await waitUntil { session2.isConnected })
        // Late events from cancelled run #1 must be dropped by generation.
        session1.emit(.transcriptComplete("stale from file 1"))
        session1.emit(.failed("stale error from file 1"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(diagnostics.isStreamingFile)

        session2.resolveReady(true)
        session2.emit(.translationComplete("fresh from file 2"))

        try #require(await waitUntilMain(timeout: .seconds(3)) { !diagnostics.isStreamingFile })
        #expect(session1.sentChunkCount == 0)
        #expect(session1.finishCallCount == 0)
        #expect(session2.sentChunkCount >= 1)
        #expect(session2.finishCallCount == 1)
        #expect(diagnostics.fileLines.contains { $0.text == "fresh from file 2" })
        #expect(!diagnostics.fileLines.contains { $0.text.contains("stale") })
        #expect(!diagnostics.fileLines.contains { $0.text == t("diagnostics.file.sessionFailed") })
    }

    /// Cancelling while run #1 is waiting inside `finish()` and immediately
    /// starting run #2 must wake run #1 via `close()`, ignore run #1's late
    /// `.finished` event, and leave run #2 active until it completes.
    @Test func cancellingDuringFinishIsolatesImmediatelyStartedNextRun() async throws {
        let file1 = try writeTemporaryWAV(seconds: 0.15)
        let file2 = try writeTemporaryWAV(seconds: 0.3)
        defer {
            try? FileManager.default.removeItem(at: file1)
            try? FileManager.default.removeItem(at: file2)
        }

        let session1 = StubFileSession(autoReady: true, autoFinish: false)
        let session2 = StubFileSession(autoReady: false, autoFinish: true)
        let createdCount = Mutex(0)

        let model = makeSubtitleModel()
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in
            .qwen(.init(apiKey: "key", workspaceID: "llm-valid"))
        }
        diagnostics.makeSessionForTesting = { _ in
            let index = createdCount.withLock { value -> Int in
                value += 1
                return value
            }
            return index == 1 ? session1 : session2
        }

        diagnostics.streamFile(at: file1, using: model)
        try #require(await waitUntil(timeout: .seconds(3)) { session1.finishCallCount == 1 })

        diagnostics.cancelFileStream()
        #expect(session1.isClosed)

        diagnostics.streamFile(at: file2, using: model)
        try #require(await waitUntil { session2.isConnected })
        session1.emit(.finished)
        try await Task.sleep(for: .milliseconds(30))
        #expect(diagnostics.isStreamingFile)
        #expect(!diagnostics.fileLines.contains { $0.text == t("diagnostics.file.finished") })

        session2.resolveReady(true)
        try #require(await waitUntilMain(timeout: .seconds(3)) { !diagnostics.isStreamingFile })
        #expect(session2.sentChunkCount >= 1)
        #expect(session2.finishCallCount == 1)
    }

    /// Cancelling mid-stream (clicking Cancel or leaving DiagnosticsView)
    /// must close the client immediately, stop sending further audio chunks,
    /// and skip `finish()` instead of draining for 5-10 seconds.
    @Test func cancellingMidStreamClosesClientImmediatelyAndSkipsFinish() async throws {
        let wav = try writeTemporaryWAV(seconds: 2.0)
        defer { try? FileManager.default.removeItem(at: wav) }

        let session = StubFileSession(autoReady: true, autoFinish: false)
        let model = makeSubtitleModel()
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in
            .qwen(.init(apiKey: "key", workspaceID: "llm-valid"))
        }
        diagnostics.makeSessionForTesting = { _ in session }

        var atCancel: (chunks: Int, closed: Bool, streaming: Bool)?
        session.onFirstSend { [weak diagnostics, weak session] in
            guard let diagnostics, let session else { return }
            diagnostics.cancelFileStream()
            atCancel = (session.sentChunkCount, session.isClosed, diagnostics.isStreamingFile)
        }
        diagnostics.streamFile(at: wav, using: model)
        try #require(await waitUntilMain(timeout: .seconds(2)) { atCancel != nil })
        let snapshot = try #require(atCancel)
        #expect(snapshot.chunks == 1)
        #expect(snapshot.closed)
        #expect(!snapshot.streaming)

        try await Task.sleep(for: .milliseconds(250))
        #expect(session.sentChunkCount <= snapshot.chunks + 1)
        #expect(session.sentChunkCount < 10)
        #expect(session.finishCallCount == 0)
        #expect(!diagnostics.fileLines.contains { $0.isError })
    }

    /// Cancelling while `CredentialStore.load` is blocked (e.g. Keychain prompt)
    /// must release the security-scoped file access immediately instead of
    /// holding it until the blocked load returns, and must never double-release.
    @Test func cancellingDuringBlockedCredentialLoadReleasesScopedAccessImmediately() async throws {
        let wav = try writeTemporaryWAV(seconds: 0.2)
        defer { try? FileManager.default.removeItem(at: wav) }

        let enteredLoad = Mutex(false)
        let loadGate = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let releaseGate = {
            let continuation = loadGate.withLock { value -> CheckedContinuation<Void, Never>? in
                let pending = value
                value = nil
                return pending
            }
            continuation?.resume()
        }
        defer { releaseGate() }
        let sessionCreated = Mutex(false)
        let scopeState = Mutex<(active: Bool, releases: Int)>((false, 0))

        let model = makeSubtitleModel()
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in
            await withCheckedContinuation { continuation in
                loadGate.withLock { $0 = continuation }
                enteredLoad.withLock { $0 = true }
            }
            return .qwen(.init(apiKey: "key", workspaceID: "llm-valid"))
        }
        diagnostics.makeSessionForTesting = { _ in
            sessionCreated.withLock { $0 = true }
            return StubFileSession()
        }
        diagnostics.acquireFileAccessForTesting = { _ in
            scopeState.withLock { $0.active = true }
            return {
                scopeState.withLock {
                    $0.active = false
                    $0.releases += 1
                }
            }
        }

        diagnostics.streamFile(at: wav, using: model)
        try #require(await waitUntil(timeout: .seconds(2)) { enteredLoad.withLock { $0 } })
        #expect(scopeState.withLock { $0.active })

        diagnostics.cancelFileStream()
        // Scoped access must already be released while credential lookup is still blocked.
        #expect(scopeState.withLock { !$0.active && $0.releases == 1 })
        #expect(!diagnostics.isStreamingFile)

        releaseGate()
        try await Task.sleep(for: .milliseconds(40))
        #expect(!sessionCreated.withLock { $0 })
        #expect(scopeState.withLock { !$0.active && $0.releases == 1 })
    }

    /// Leaving the Diagnostics tab destroys DiagnosticsView and drops the model.
    /// The active stream must tear down on `isolated deinit` so paid cloud
    /// traffic cannot continue invisibly in the background, and scoped file
    /// access must close cleanly.
    @Test func deallocatingModelCancelsActiveFileStreamAndReleasesScopedAccess() async throws {
        let wav = try writeTemporaryWAV(seconds: 2.0)
        defer { try? FileManager.default.removeItem(at: wav) }

        let session = StubFileSession(autoReady: true, autoFinish: false)
        let scopeState = Mutex<(active: Bool, releases: Int)>((false, 0))
        let model = makeSubtitleModel()

        var diagnostics: DiagnosticsModel? = DiagnosticsModel()
        diagnostics?.loadCredentialsForTesting = { _ in
            .qwen(.init(apiKey: "key", workspaceID: "llm-valid"))
        }
        diagnostics?.makeSessionForTesting = { _ in session }
        diagnostics?.acquireFileAccessForTesting = { _ in
            scopeState.withLock { $0.active = true }
            return {
                scopeState.withLock {
                    $0.active = false
                    $0.releases += 1
                }
            }
        }

        session.onFirstSend { diagnostics = nil }
        defer { session.setOnSendAudio(nil) }
        diagnostics?.streamFile(at: wav, using: model)
        try #require(await waitUntilMain(timeout: .seconds(2)) { diagnostics == nil })
        #expect(session.sentChunkCount == 1)

        try #require(await waitUntil(timeout: .seconds(2)) { session.isClosed })
        try #require(await waitUntil(timeout: .seconds(2)) { scopeState.withLock { !$0.active && $0.releases == 1 } })
        let chunksAfterDeinit = session.sentChunkCount
        try await Task.sleep(for: .milliseconds(250))
        #expect(session.sentChunkCount == chunksAfterDeinit)
        #expect(session.sentChunkCount < 10)
        #expect(session.finishCallCount == 0)
    }

    /// Security-scoped access must stay open across the async keychain load
    /// and WebSocket handshake through actual `AVAudioFile` reading, then be
    /// released exactly once.
    @Test func securityScopedAccessStaysActiveDuringFileReadAndReleasesOnce() async throws {
        let wav = try writeTemporaryWAV(seconds: 0.2)
        defer { try? FileManager.default.removeItem(at: wav) }

        let session = StubFileSession(autoReady: true, autoFinish: true)
        let scopeState = Mutex<(acquires: Int, releases: Int, active: Bool, activeDuringSend: Bool?)>(
            (0, 0, false, nil)
        )
        session.setOnSendAudio {
            scopeState.withLock {
                if $0.activeDuringSend == nil { $0.activeDuringSend = $0.active }
            }
        }

        let model = makeSubtitleModel()
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in
            .qwen(.init(apiKey: "key", workspaceID: "llm-valid"))
        }
        diagnostics.makeSessionForTesting = { _ in session }
        diagnostics.acquireFileAccessForTesting = { _ in
            scopeState.withLock {
                $0.acquires += 1
                $0.active = true
            }
            return {
                scopeState.withLock {
                    $0.releases += 1
                    $0.active = false
                }
            }
        }

        diagnostics.streamFile(at: wav, using: model)
        #expect(scopeState.withLock { $0.acquires == 1 && $0.active })

        try #require(await waitUntilMain(timeout: .seconds(3)) { !diagnostics.isStreamingFile })
        let finalState = scopeState.withLock { $0 }
        #expect(finalState.activeDuringSend == true)
        #expect(finalState.acquires == 1)
        #expect(finalState.releases == 1)
        #expect(!finalState.active)
    }

    /// Non-cancellation read errors (e.g. a file truncated mid-stream) must
    /// still report the read error and finish the healthy session so already
    /// uploaded speech is not discarded.
    @Test func midStreamReadErrorStillFinishesHealthySession() async throws {
        let wav = try writeTemporaryWAV(seconds: 0.6)
        defer { try? FileManager.default.removeItem(at: wav) }

        let truncated = Mutex(false)
        let session = StubFileSession(autoReady: true, autoFinish: true)
        session.setOnSendAudio {
            let shouldTruncate = truncated.withLock { done -> Bool in
                guard !done else { return false }
                done = true
                return true
            }
            if shouldTruncate, let handle = try? FileHandle(forWritingTo: wav) {
                try? handle.truncate(atOffset: 44)
                try? handle.close()
            }
        }

        let model = makeSubtitleModel()
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in
            .qwen(.init(apiKey: "key", workspaceID: "llm-valid"))
        }
        diagnostics.makeSessionForTesting = { _ in session }

        diagnostics.streamFile(at: wav, using: model)
        try #require(await waitUntilMain(timeout: .seconds(3)) { !diagnostics.isStreamingFile })
        #expect(session.sentChunkCount >= 1)
        #expect(session.finishCallCount == 1)
        #expect(diagnostics.fileLines.contains { $0.isError })
    }

    @Test func normalCompletionSealsFileEventsWithoutLosingTheFinalLine() async throws {
        let wav = try writeTemporaryWAV(seconds: 0.1)
        defer { try? FileManager.default.removeItem(at: wav) }
        let session = StubFileSession(autoReady: true, autoFinish: true)
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in .qwen(.init(apiKey: "k", workspaceID: "test")) }
        diagnostics.makeSessionForTesting = { _ in session }
        session.setOnSendAudio { [weak session] in session?.emit(.translationComplete("final")) }
        diagnostics.streamFile(at: wav, using: makeSubtitleModel())
        try #require(await waitUntilMain { !diagnostics.isStreamingFile })
        #expect(diagnostics.fileLines.contains { $0.text == "final" })
        #expect(diagnostics.fileLines.last?.text == t("diagnostics.file.finished"))
        let saved = diagnostics.fileLines
        session.emit(.translationComplete("late"))
        session.emit(.failed("late failure"))
        await Task.yield()
        #expect(diagnostics.fileLines == saved)
    }

    @Test func closedQwenSessionIgnoresLateReadyFrame() async {
        let client = QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "llm-valid", targetLanguage: "zh"
        ))
        client.installOpenSessionForTesting()
        client.close()
        client.receiveFrameForTesting(#"{"type":"session.updated","session":{}}"#)
        #expect(await client.waitUntilReady(timeout: 0.1) == false)
    }

    @Test func oneReadyTimeoutDoesNotCancelOtherCallers() async throws {
        let client = QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "llm-valid", targetLanguage: "zh"
        ))
        defer { client.close() }
        let patient = Task { await client.waitUntilReady(timeout: 3) }
        await Task.yield()
        let impatient = await client.waitUntilReady(timeout: 0.03)
        #expect(!impatient)
        client.receiveFrameForTesting(#"{"type":"session.updated","session":{}}"#)
        #expect(await patient.value)
    }

    @Test func concurrentFinishWaitsForOneAcknowledgement() async throws {
        let client = QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "llm-valid", targetLanguage: "zh"
        ))
        defer { client.close() }
        client.installOpenSessionForTesting()
        let sent = Mutex(0)
        client.outboundSendForTesting = { text, complete in
            if text.contains("session.finish") { sent.withLock { $0 += 1 } }
            complete(nil)
        }
        let done = Mutex(0)
        let tasks = (0..<2).map { _ in
            Task {
                await client.finish()
                done.withLock { $0 += 1 }
            }
        }
        try #require(await waitUntil { sent.withLock { $0 > 0 } })
        #expect(done.withLock { $0 } == 0)
        client.receiveFrameForTesting(#"{"type":"session.finished"}"#)
        try #require(await waitUntil(timeout: .seconds(1)) { done.withLock { $0 == 2 } })
        for task in tasks { await task.value }
        #expect(sent.withLock { $0 } == 1)
    }

    @Test func immediateFinishAcknowledgementCannotBeLost() async throws {
        let client = QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "llm-valid", targetLanguage: "zh"
        ))
        client.installOpenSessionForTesting()
        client.beforeOutboundEnqueueForTesting = { [weak client] in
            client?.receiveFrameForTesting(#"{"type":"session.finished"}"#)
        }
        let done = Mutex(false)
        let finish = Task {
            await client.finish()
            done.withLock { $0 = true }
        }
        defer { client.close() }
        try #require(await waitUntil(timeout: .seconds(1)) { done.withLock { $0 } })
        await finish.value
        #expect(client.isFailed)
    }

    /// Real default provider (`QwenTranslationClient`):
    /// 1. `close()` wakes a waiting `waitUntilReady(timeout:)`.
    /// 2. `close()` wakes a waiting `finish()`.
    /// 3. Closing during the send wakes `finish()` without waiting for its timeout.
    /// 4. Concurrent inbound frame delivery during `cancelFileStream()` does not
    ///    race on `onEvent` or leak stale lines into the panel.
    @Test func qwenCloseWakesReadyAndFinishAndIsolatesConcurrentCancel() async throws {
        let readyClient = QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "llm-valid", targetLanguage: "zh", sourceLanguage: "en"
        ))
        let readyDone = Mutex<Bool?>(nil)
        let readyTask = Task {
            let result = await readyClient.waitUntilReady(timeout: 5)
            readyDone.withLock { $0 = result }
        }
        try await Task.sleep(for: .milliseconds(30))
        readyClient.close()
        let wokeReady = await waitUntil(timeout: .seconds(1)) { readyDone.withLock { $0 != nil } }
        #expect(wokeReady)
        #expect(readyDone.withLock { $0 } == false)
        await readyTask.value

        let finishClient = QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "llm-valid", targetLanguage: "zh", sourceLanguage: "en"
        ))
        let sawFinishFrame = Mutex(false)
        finishClient.outboundSendForTesting = { text, completion in
            if text.contains("session.finish") { sawFinishFrame.withLock { $0 = true } }
            completion(nil)
        }
        finishClient.installOpenSessionForTesting()
        let finishDone = Mutex(false)
        let finishTask = Task {
            await finishClient.finish()
            finishDone.withLock { $0 = true }
        }
        try #require(await waitUntil(timeout: .seconds(1)) { sawFinishFrame.withLock { $0 } })
        try await Task.sleep(for: .milliseconds(30))
        finishClient.close()
        let wokeFinish = await waitUntil(timeout: .seconds(1)) { finishDone.withLock { $0 } }
        #expect(wokeFinish)
        await finishTask.value

        // Close during send, before the outbound queue even sees the frame.
        let racingFinishClient = QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "llm-valid", targetLanguage: "zh", sourceLanguage: "en"
        ))
        racingFinishClient.outboundSendForTesting = { _, completion in completion(nil) }
        racingFinishClient.installOpenSessionForTesting()
        racingFinishClient.beforeOutboundEnqueueForTesting = { [weak racingFinishClient] in
            racingFinishClient?.close()
        }
        let racingDone = Mutex(false)
        let racingTask = Task {
            await racingFinishClient.finish()
            racingDone.withLock { $0 = true }
        }
        let wokeRacing = await waitUntil(timeout: .seconds(1)) { racingDone.withLock { $0 } }
        #expect(wokeRacing)
        await racingTask.value

        // Real QwenTranslationClient receiving frames from a background queue
        // concurrently with `cancelFileStream()` must not race on `onEvent`.
        let wav = try writeTemporaryWAV(seconds: 0.4)
        defer { try? FileManager.default.removeItem(at: wav) }
        let liveClient = QwenTranslationClient(config: .init(
            apiKey: "test", workspaceID: "llm-valid", targetLanguage: "zh", sourceLanguage: "en"
        ))
        let sawAudioFrame = Mutex(false)
        liveClient.outboundSendForTesting = { text, completion in
            if text.contains("input_audio_buffer.append") { sawAudioFrame.withLock { $0 = true } }
            completion(nil)
        }
        liveClient.installOpenSessionForTesting()
        let model = makeSubtitleModel()
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in
            .qwen(.init(apiKey: "test", workspaceID: "llm-valid"))
        }
        diagnostics.makeSessionForTesting = { _ in liveClient }
        diagnostics.streamFile(at: wav, using: model)
        try #require(await waitUntil(timeout: .seconds(2)) { sawAudioFrame.withLock { $0 } })

        let frame = #"{"type":"conversation.item.input_audio_transcription.completed","transcript":"concurrent"}"#
        let pump = Task.detached {
            for _ in 0..<200 {
                liveClient.receiveFrameForTesting(frame)
            }
        }
        diagnostics.cancelFileStream()
        await pump.value
        try await Task.sleep(for: .milliseconds(30))
        #expect(!diagnostics.isStreamingFile)
        #expect(!diagnostics.fileLines.contains { $0.text == "concurrent" })
    }
}

extension DiagnosticsModelTests {
    @Test func revisingAFileItemPreservesItsPositionAcrossSpeakersAndStreams() async throws {
        let file = try writeTemporaryWAV(seconds: 0.05)
        defer { try? FileManager.default.removeItem(at: file) }
        let client = StubFileSession()
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in .qwen(.init(apiKey: "k", workspaceID: "test")) }
        diagnostics.makeSessionForTesting = { _ in client }
        let first = TranslationEvent.Identity(streamID: "a", itemID: "1")
        let second = TranslationEvent.Identity(streamID: "a", itemID: "2")
        let repeated = TranslationEvent.Identity(streamID: "b", itemID: "1")
        client.setOnSendAudio { [weak client] in
            client?.emit(.identified(first, .transcriptComplete("一个长句")))
            client?.emit(.identified(first, .translationComplete("A long")))
            client?.emit(.identified(second, .translationComplete("Yes.")))
            client?.emit(.identified(first, .translationComplete("A long sentence.")))
            client?.emit(.identified(repeated, .translationComplete("Yes.")))
        }
        diagnostics.streamFile(at: file, using: makeSubtitleModel())
        try #require(await waitUntilMain { !diagnostics.isStreamingFile })
        #expect(diagnostics.fileLines.filter { $0.kind != .status }.map(\.text)
                == ["一个长句", "A long sentence.", "Yes.", "Yes."])
    }

    @Test func stoppingDrainsFinalTextAndBoundsAnUnresponsiveProvider() async throws {
        let model = makeSubtitleModel()
        model.beginForTesting(scope: .localOnly, preserveTranscript: false)
        let client = StubFileSession(autoFinish: false)
        let batch = model.makeLocalEventBatcherForTesting(client: client)
        let id = TranslationEvent.Identity(streamID: "one", itemID: "last")
        client.emit(.sessionReady)
        client.emit(.identified(id, .transcriptComplete("收到")))
        model.finishAndStop(timeout: .milliseconds(100))
        #expect(model.isFinishing)
        let session = model.liveSessionID
        model.clearEntries()
        #expect(model.liveSessionID == session)
        client.emit(.identified(id, .translationComplete("Received.")))
        try #require(await waitUntilMain { !model.isRunning })
        #expect(!model.isFinishing)
        #expect(client.isClosed)
        #expect(model.history.records.count == 1)
        #expect(model.history.record(id: session)?.turns.map(\.transcript) == ["收到"])
        #expect(model.history.record(id: session)?.turns.map(\.translation) == ["Received."])
        #expect(model.displayedAudioNotice == t("audio.finalizeTimeout"))
        model.beginForTesting(preserveTranscript: false)
        #expect(model.displayedAudioNotice == nil)
        batch.submit(.transcriptComplete("stale"))
        batch.flush()
        #expect(model.entryCount == 0)
        model.stop()
    }

    @Test func finalizationFailureRemainsVisibleUntilClearingTheBoard() async throws {
        let model = makeSubtitleModel()
        model.beginForTesting(preserveTranscript: false)
        let client = StubFileSession(autoFinish: false)
        let batch = model.makeLocalEventBatcherForTesting(client: client)
        batch.submit(.sessionReady)
        batch.submit(.transcriptComplete("first"))
        model.finishAndStop()
        try #require(await waitUntilMain { client.finishCallCount == 1 })
        client.fail("incomplete transcript")
        client.close()
        try #require(await waitUntilMain { !model.isRunning })
        #expect(model.displayedAudioNotice == "incomplete transcript")
        model.clearEntries()
        #expect(model.displayedAudioNotice == nil)
    }

    @Test func finishingAResponsiveSessionDoesNotWaitForTheDeadline() async throws {
        let model = makeSubtitleModel()
        model.beginForTesting(preserveTranscript: false)
        let client = StubFileSession()
        let batch = model.makeLocalEventBatcherForTesting(client: client)
        batch.submit(.sessionReady)
        batch.submit(.transcriptComplete("done"))
        model.finishAndStop(timeout: .seconds(20))
        try #require(await waitUntilMain { !model.isRunning })
        #expect(client.finishCallCount == 1)
        #expect(model.history.records.first?.turns.first?.transcript == "done")
        #expect(model.audioNotice == nil)
        #expect(model.displayedAudioNotice == nil)
    }

    @Test func captureTailIsFlushedOnlyOnce() async throws {
        let session = StubFileSession()
        let path = SubtitleModel.AudioPath(direction: .local)
        path.install(client: session)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320))
        buffer.frameLength = 320
        buffer.floatChannelData![0].initialize(repeating: 0.25, count: 320)
        path.enqueue(buffer)
        path.drainForTesting()
        #expect(session.sentChunkCount == 0)
        await path.flushTail()
        await path.flushTail()
        #expect(session.sentChunkCount == 1)
    }
}

extension DiagnosticsModelTests {
    @Test(arguments: [SubtitleModel.HoldSource.shortcut, .button, .accessibility])
    func routeRebuildCannotUploadSpeechWhileTheUserStillHoldsOriginal(source: SubtitleModel.HoldSource) throws {
        let model = makeSubtitleModel()
        model.beginForTesting(scope: .localOnly, preserveTranscript: false)
        model.installLocalPlayerForTesting(TranslationPlayer(manualRendering: true))
        model.setHoldsOriginal(true, source: source)
        model.stop(preserveRouteWatcher: true)
        #expect(model.holdsOriginal)
        model.beginForTesting(scope: .localOnly, preserveTranscript: true)
        model.installLocalPlayerForTesting(TranslationPlayer(manualRendering: true))
        let client = StubFileSession()
        _ = model.makeLocalEventBatcherForTesting(client: client)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 640))
        buffer.frameLength = 640
        buffer.floatChannelData![0].initialize(repeating: 0.25, count: 640)
        for _ in 0..<3 { model.feedLocalAudioForTesting(buffer) }
        #expect(client.sentChunkCount > 0)
        #expect(client.peak == 0)
        #expect(model.agent.isOriginalHeld && !model.agent.canHandBack)
        model.setHoldsOriginal(false, source: source)
        for _ in 0..<3 { model.feedLocalAudioForTesting(buffer) }
        #expect(client.peak > 0)
        model.stop()
        #expect(!model.holdsOriginal && !model.canHoldOriginal)
    }
}

extension DiagnosticsModelTests {
    @Test(arguments: [false, true])
    func rejectedSessionKeepsThePreviousBoardUnlessNewTextArrived(lateText: Bool) {
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.savesHistory = false
            model.beginForTesting(mode: .transcribe, scope: .remoteOnly, preserveTranscript: false)
            model.ingestForTesting(.transcriptComplete("previous"), mode: .transcribe, scope: .remoteOnly)
            model.stop()
            let previous = model.boardRecord
            model.savesHistory = true
            model.beginForTesting(scope: .localOnly, preserveTranscript: false)
            let newID = model.liveSessionID
            let client = StubFileSession(autoReady: false)
            let batch = model.makeLocalEventBatcherForTesting(client: client)
            client.fail("rejected")
            if lateText {
                client.emit(.transcriptComplete("final text"))
                client.emit(.translationComplete("末句"))
            }
            batch.flush()
            #expect(!model.isRunning && client.isClosed)
            #expect(model.status == .failed("rejected"))
            if lateText {
                #expect(model.liveSessionID == newID)
                #expect(model.history.record(id: newID)?.turns.map(\.translation) == ["末句"])
            } else {
                #expect(model.boardRecord == previous)
                #expect(model.runningMode == .transcribe && model.runningScope == .remoteOnly)
                model.clearEntries()
                #expect(model.history.records.isEmpty)
            }
        }
    }
}

extension DiagnosticsModelTests {
    @Test(arguments: [false, true])
    func aDisconnectBeforeFinishKeepsPartialTextAndReportsOneError(explicitError: Bool) async throws {
        let file = try writeTemporaryWAV(seconds: 0.5)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = StubFileSession()
        let diagnostics = DiagnosticsModel()
        diagnostics.loadCredentialsForTesting = { _ in .qwen(.init(apiKey: "k", workspaceID: "test")) }
        diagnostics.makeSessionForTesting = { _ in session }
        session.setOnSendAudio { [weak session] in
            session?.emit(.translationComplete("partial"))
            if explicitError { session?.fail("connection closed") }
            else { session?.close() }
        }
        diagnostics.streamFile(at: file, using: makeSubtitleModel())
        try #require(await waitUntilMain { !diagnostics.isStreamingFile })
        #expect(session.isClosed)
        #expect(diagnostics.fileLines.filter { $0.kind == .translation }.map(\.text) == ["partial"])
        let errors = diagnostics.fileLines.filter(\.isError)
        #expect(errors.count == 1)
        #expect(errors.first?.text == (explicitError ? t("diagnostics.file.error", "connection closed")
                                                     : t("diagnostics.file.incomplete")))
        #expect(!diagnostics.fileLines.contains { $0.text == t("diagnostics.file.finished") })
    }
}

extension DiagnosticsModelTests {
    @Test(arguments: [false, true])
    func geminiLiveStopWaitsForDelayedWordsAndSkipsEmptySessions(hasInput: Bool) async throws {
        let sent = LockedBox(0)
        let server = try await LoopbackWebSocketServer { _, connection in
            LoopbackWebSocketServer.receiveText(connection) { text in
                if text.contains("\"setup\"") {
                    LoopbackWebSocketServer.send(connection, json: ["setupComplete": ["sessionId": "stop"]])
                } else if text.contains("\"realtimeInput\"") {
                    let count = sent.withLock { $0 += 1; return $0 }
                    if count == 23 {
                        LoopbackWebSocketServer.send(connection, json: [
                            "serverContent": [
                                "inputTranscription": ["text": "末句"],
                                "outputTranscription": ["text": "Final words."],
                            ],
                        ])
                    }
                }
            }
        }
        defer { server.stop() }
        let client = GeminiTranslationClient(config: .init(
            auth: .developerAPIKey("fixture"), sourceLanguage: "zh", targetLanguage: "en",
            wantsAudio: false, customURL: server.url, finishDrainMaxSeconds: 3.2
        ))
        let model = makeSubtitleModel()
        model.beginForTesting(scope: .localOnly, preserveTranscript: false)
        _ = model.makeLocalEventBatcherForTesting(client: client)
        defer { model.stop() }
        client.connect()
        try #require(await client.waitUntilReady(timeout: 5))
        if hasInput { client.sendAudio(Data(repeating: 16, count: 3200)) }
        model.finishAndStop()
        try #require(await waitUntilMain(timeout: .seconds(7)) { !model.isRunning })
        #expect(model.audioNotice == nil)
        if hasInput {
            #expect(sent.current >= 23)
            #expect(model.history.records.first?.turns.map(\.translation) == ["Final words."])
        } else {
            #expect(sent.current == 0)
            #expect(model.history.records.isEmpty)
        }
    }
}
