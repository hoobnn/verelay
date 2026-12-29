import AVFoundation
import Foundation
import Testing
@testable import Verelay

@MainActor @Suite(.serialized)
struct SessionBoundaryTests {
    @Test func openTurnsReceiveTheirFinalTextInTheOriginalOrderAfterArchival() async {
        let board = SubtitleBoard(mode: .translate)
        let first = TranslationEvent.Identity(streamID: "mic", itemID: "first")
        let middle = TranslationEvent.Identity(streamID: "mic", itemID: "second")
        board.apply(.identified(first, .transcriptComplete("First")), from: .local)
        for index in 0..<1_100 {
            if index.isMultiple(of: 100) { await Task.yield() }
            if index == 250 { board.apply(.identified(middle, .transcriptComplete("Middle")), from: .local) }
            let key = TranslationEvent.Identity(streamID: "app", itemID: String(index))
            board.apply(.identified(key, .transcriptComplete("line \(index)")), from: .remote)
            board.apply(.identified(key, .translationComplete("译文 \(index)")), from: .remote)
        }
        board.apply(.identified(middle, .translationComplete("中间")), from: .local)
        board.apply(.identified(first, .translationComplete("第一")), from: .local)
        let turns = board.turns
        #expect(board.entries.count <= 502)
        #expect(turns.count == 1102 && board.entryCount == turns.count)
        #expect(turns[0].translation == "第一")
        #expect(turns[250].transcript == "line 249")
        #expect(turns[251].translation == "中间")
        #expect(turns[252].transcript == "line 250")
        #expect(turns.last?.transcript == "line 1099")
    }

    @Test func silenceAndLateAliasesDoNotReplaceVisibleRowsOrInflateCounts() {
        let board = SubtitleBoard(mode: .transcribe)
        board.apply(.transcriptComplete("keep"), from: .remote)
        for n in 0..<525 {
            let key = TranslationEvent.Identity(streamID: "app", itemID: String(n))
            board.apply(.identified(key, .transcriptComplete("   ")), from: .remote)
        }
        #expect(board.entryCount == 1 && board.turns.count == 1)
        #expect(board.visibleEntries.map(\.entry.transcript) == ["keep"])
        board.clear()
        board.mode = .translate
        let input = TranslationEvent.Identity(streamID: "s", itemID: "a")
        let output = TranslationEvent.Identity(streamID: "s", itemID: "b")
        board.apply(.identified(input, .transcriptComplete("Hello")), from: .local)
        board.apply(.identified(output, .translationComplete("你好")), from: .local)
        #expect(board.entryCount == 2)
        board.apply(.identified(output, .itemLinked(output: "b", source: "a")), from: .local)
        #expect(board.entryCount == 1 && board.turns.first?.translation == "你好")
    }

    @Test func stoppingAndClearingDrainAcceptedEventsBeforeChangingTheBoard() throws {
        let model = SubtitleModel()
        model.beginForTesting(preserveTranscript: false)
        let id = model.liveSessionID
        let batch = model.makeLocalEventBatcherForTesting()
        batch.submit(.transcriptComplete("first"))
        batch.submit(.translationComplete("一"))
        model.clearEntries()
        #expect(model.history.record(id: id)?.turns.map(\.translation) == ["一"])
        #expect(model.entryCount == 0)
        let next = model.liveSessionID
        batch.submit(.transcriptComplete("second"))
        batch.submit(.translationComplete("二"))
        model.stop(preserveRouteWatcher: true)
        #expect(model.history.record(id: next)?.turns.map(\.translation) == ["二"])
        model.beginForTesting(preserveTranscript: true)
        let current = model.makeLocalEventBatcherForTesting()
        current.submit(.transcriptComplete("third"))
        current.submit(.translationComplete("三"))
        model.stop()
        #expect(model.history.record(id: next)?.turns.map(\.translation) == ["二", "三"])
        #expect(model.history.records.count == 2)
    }

    @Test(arguments: [false, true])
    func deletedSessionsStayDeletedAcrossClearAndReload(deleteAll: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SessionHistory(directory: directory)
        while !history.isLoaded { await Task.yield() }
        let model = SubtitleModel(history: history)
        model.beginForTesting(preserveTranscript: false)
        model.ingestForTesting(.transcriptComplete("keep on board"))
        model.stop()
        try #require(history.records.count == 1)
        if deleteAll { history.deleteAll() } else { history.delete(model.liveSessionID) }
        #expect(model.boardRecord?.turns.first?.transcript == "keep on board")
        model.clearEntries()
        history.flush()
        #expect(history.records.isEmpty)
        #expect(!history.needsRetry)
        #expect(SessionHistory.readAll(in: directory).isEmpty)
    }

    @Test func optedOutBoardIsNotSavedRetroactively() {
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.savesHistory = false
            model.beginForTesting(preserveTranscript: false)
            model.ingestForTesting(.transcriptComplete("temporary"))
            model.stop()
            model.savesHistory = true
            model.clearEntries()
            #expect(model.history.records.isEmpty)
        }
    }

    @Test func disablingRecordingKeepsAlreadyCapturedAudioUntilTheFirstTranscriptArrives() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SessionHistory(directory: directory)
        let model = SubtitleModel(history: history)
        SubtitleModel.withTemporaryDefaults {
            model.savesHistory = true
            model.savesRecording = true
            model.beginForTesting(preserveTranscript: false)
        }
        try #require(model.isRecording)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 640))
        audio.frameLength = 640
        audio.floatChannelData![0].initialize(repeating: 0.25, count: 640)
        for _ in 0..<6 { model.feedAgentAudioForTesting(audio) }
        SubtitleModel.withTemporaryDefaults { model.savesRecording = false }
        #expect(!model.isRecording)
        let id = model.liveSessionID
        let file = try #require(history.recordings(for: id).first)
        let frames = try AVAudioFile(forReading: file).length
        #expect(frames > 0)
        SubtitleModel.withTemporaryDefaults { model.savesRecording = true }
        model.ingestForTesting(.transcriptComplete("final"))
        model.stop(preserveRouteWatcher: true)
        model.beginForTesting(preserveTranscript: true)
        #expect(!model.isRecording)
        model.feedAgentAudioForTesting(audio)
        model.clearEntries()
        #expect(!model.isRecording)
        model.stop()
        history.flush()
        #expect(history.record(id: id)?.turns.first?.transcript == "final")
        #expect(try AVAudioFile(forReading: file).length == frames)
    }

    @Test func optingOutOfHistoryAlsoStopsAudioAcrossInternalRestarts() {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel(history: SessionHistory(directory: directory))
            model.savesRecording = true
            model.savesHistory = true
            model.beginForTesting(preserveTranscript: false)
            #expect(model.isRecording)
            model.savesHistory = false
            #expect(!model.isRecording)
            model.stop(preserveRouteWatcher: true)
            model.beginForTesting(preserveTranscript: true)
            #expect(!model.isRecording)
            model.stop()
        }
    }
}

extension SessionBoundaryTests {
    @Test func aBlockedAudioObserverCannotHideAcceptedTextFromStop() async throws {
        let entered = LockedBox(false)
        let unblock = DispatchSemaphore(value: 0)
        let released = LockedBox(false)
        let audio = LockedBox(0)
        let delivered = LockedBox([String]())
        let batch = TranslationEventBatcher(label: "test.pending-final") { events in
            for event in events {
                if case .translationComplete(let text) = event.payload { delivered.withLock { $0.append(text) } }
            }
        } deliverAudio: { _ in audio.withLock { $0 += 1 } } audioEvent: { _ in
            entered.withLock { $0 = true }
            if unblock.wait(timeout: .now() + 3) == .success {
                released.withLock { $0 = true }
            }
        }
        // The observer deliberately blocks. Keep it off the cooperative
        // pool so the test can still run stop() on a single worker.
        let producer = DispatchQueue(label: "test.blocked-observer")
        producer.async {
            batch.submit(.identified(.init(streamID: "stream", itemID: "a"), .translationComplete("last")))
        }
        let started = await waitUntil(timeout: .seconds(2)) { entered.current }
        batch.flush(closing: true)
        #expect(delivered.current == ["last"])
        unblock.signal()
        await withCheckedContinuation { done in producer.async { done.resume() } }
        batch.submit(.audio(Data(repeating: 1, count: 200)))
        #expect(started)
        #expect(released.current)
        #expect(delivered.current == ["last"])
        #expect(audio.current == 0)
    }
}

extension SessionBoundaryTests {
    @Test(arguments: [false, true])
    func reEnablingHistoryDoesNotSaveOptedOutAudioOrText(startWithHistory: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        SubtitleModel.withTemporaryDefaults {
            let history = SessionHistory(directory: directory)
            let model = SubtitleModel(history: history)
            model.savesRecording = true
            model.savesHistory = startWithHistory
            model.beginForTesting(preserveTranscript: false)
            if startWithHistory {
                model.ingestForTesting(.transcriptComplete("saved"))
                model.stop(preserveRouteWatcher: true)
                model.beginForTesting(preserveTranscript: true)
                model.savesHistory = false
            }
            model.ingestForTesting(.transcriptComplete("private"))
            model.savesHistory = true
            model.stop(preserveRouteWatcher: true)
            model.beginForTesting(preserveTranscript: true)
            #expect(!model.isRecording)
            #expect(model.transcriptText.contains("private"))
            model.clearEntries()
            model.ingestForTesting(.transcriptComplete("same call"))
            #expect(!model.isRecording)
            model.stop()
            model.beginForTesting(preserveTranscript: false)
            #expect(model.isRecording)
            model.ingestForTesting(.transcriptComplete("new call"))
            model.stop()
            history.flush()
            let stored = SessionHistory.readAll(in: directory).flatMap(\.turns).map(\.transcript).sorted()
            #expect(stored == (startWithHistory ? ["new call", "saved"] : ["new call"]))
        }
    }
}

extension SessionBoundaryTests {
    private func prepareOfflineStart(_ model: SubtitleModel, scope: SubtitleModel.CaptureScope) -> LockedBox<Bool> {
        SubtitleModel.withTemporaryDefaults {
            model.agentEnabled = false
            model.provider = .openai
            model.scope = scope
            model.inputDeviceUID = ""
            model.outputDeviceUID = ""
            model.remoteOutputDeviceUID = ""
        }
        let started = LockedBox(false)
        model.loadCredentialsForTesting = { _ in .openai(.init(apiKey: "example", baseURL: "ws://127.0.0.1:1")) }
        model.resolveRouteForTesting = { _, _, _ in
            .init(input: nil, remote: nil, local: nil, snapshot: .init(input: nil, remote: nil, local: nil))
        }
        model.onAudioSessionStartForTesting = { started.withLock { $0 = true } }
        return started
    }

    @Test(arguments: [false, true], [false, true])
    func savingCanOnlyBeRevokedDuringStartup(revokeHistory: Bool, initiallyOn: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = SubtitleModel(history: SessionHistory(directory: directory))
        let started = prepareOfflineStart(model, scope: .localOnly)
        defer { model.stop() }
        SubtitleModel.withTemporaryDefaults {
            model.savesHistory = !revokeHistory || initiallyOn
            model.savesRecording = revokeHistory || initiallyOn
            model.start()
            // Still on the same actor turn. Nothing from the detached
            // credentials lookup can have opened a new board yet.
            if revokeHistory { model.savesHistory = false } else { model.savesRecording = false }
            model.savesHistory = true
            model.savesRecording = true
        }
        await model.waitForStartupForTesting()
        try #require(started.current)
        #expect(!model.isRecording)
        let first = model.liveSessionID
        #expect(model.activeHistoryID == (revokeHistory ? nil : first))
        model.ingestForTesting(.transcriptComplete("first"), from: .local, scope: .localOnly)
        model.stop()
        #expect((model.history.record(id: first) != nil) == !revokeHistory)
        started.withLock { $0 = false }
        model.start()
        await model.waitForStartupForTesting()
        try #require(started.current)
        #expect(model.isRecording && model.activeHistoryID == model.liveSessionID)
    }

    @Test func deleteAllDuringValidationDoesNotExemptTheLastClosedBoard() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SessionHistory(directory: directory)
        while !history.isLoaded { await Task.yield() }
        let model = SubtitleModel(history: history)
        _ = prepareOfflineStart(model, scope: .localOnly)
        SubtitleModel.withTemporaryDefaults {
            model.savesHistory = true
            model.beginForTesting(preserveTranscript: false)
        }
        model.ingestForTesting(.transcriptComplete("previous"))
        let previous = try #require(model.activeHistoryID)
        model.stop()
        history.flush()
        try #require(history.record(id: previous) != nil)
        let file = SessionHistory.recordingURL(for: previous, track: .local, in: directory)
        try Data([1]).write(to: file)
        model.loadCredentialsForTesting = { _ in .openai(.init(apiKey: "example", baseURL: "bad")) }
        model.start()
        #expect(model.isRunning && model.activeHistoryID == nil)
        history.deleteAll(except: model.activeHistoryID)
        await model.waitForStartupForTesting()
        #expect(!model.isRunning && model.boardRecord?.id == previous)
        model.clearEntries()
        history.flush()
        #expect(history.records.isEmpty && SessionHistory.readAll(in: directory).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test(arguments: [SubtitleModel.CaptureScope.localOnly, .remoteOnly, .both])
    func aReadyServiceCannotEraseThePreviousBoardWhenCaptureFails(scope: SubtitleModel.CaptureScope) async throws {
        let model = SubtitleModel()
        SubtitleModel.withTemporaryDefaults {
            model.savesHistory = false
            model.beginForTesting(preserveTranscript: false)
        }
        model.ingestForTesting(.transcriptComplete("previous"))
        model.stop()
        let previous = try #require(model.boardRecord)
        let started = prepareOfflineStart(model, scope: scope)
        model.start()
        defer { model.stop() }
        await model.waitForStartupForTesting()
        try #require(started.current)
        for side in SubtitleModel.Direction.allCases where scope.captures(side) {
            model.ingestForTesting(.sessionReady, from: side, scope: scope)
        }
        if scope == .both {
            model.reportCaptureForTesting(.failed("permission denied"), from: .uplink)
            for _ in 0..<300 where model.status != .failed("permission denied") {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(model.isRunning && model.status == .failed("permission denied"))
        }
        model.reportCaptureForTesting(.failed("unavailable"), from: scope == .localOnly ? .uplink : .downlink)
        for _ in 0..<300 where model.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.isRunning && model.status == .failed("unavailable"))
        #expect(!model.isWatchingRoutesForTesting)
        #expect(model.boardRecord == previous && model.history.records.isEmpty)
    }

    @Test func aSurvivingLaneKeepsTranslatingWhenMicrophoneIsUnavailable() async throws {
        let model = SubtitleModel()
        let started = prepareOfflineStart(model, scope: .both)
        model.start()
        defer { model.stop() }
        await model.waitForStartupForTesting()
        try #require(started.current)
        model.reportCaptureForTesting(.started, from: .downlink)
        model.reportCaptureForTesting(.failed("denied"), from: .uplink)
        for _ in 0..<300 where model.status != .failed("denied") { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.isRunning && model.status == .failed("denied"))
        model.ingestForTesting(.sessionReady)
        model.ingestForTesting(.transcriptComplete("hello"))
        model.ingestForTesting(.translationComplete("你好"))
        model.stop()
        #expect(model.boardRecord?.turns.map(\.translation) == ["你好"])
    }
}
