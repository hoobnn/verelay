import AppKit
import Foundation
import Testing
@testable import Verelay

@MainActor
struct SessionHistoryTests {
    private func turn(_ direction: SubtitleModel.Direction, _ transcript: String,
                      _ translation: String, at seconds: TimeInterval) -> SessionRecord.Turn {
        .init(direction: direction, startedAt: Date(timeIntervalSince1970: seconds),
              transcript: transcript, translation: translation)
    }

    private func sampleRecord() -> SessionRecord {
        SessionRecord(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: Date(timeIntervalSince1970: 1_600),
            mode: .translate, scope: .both,
            myLanguage: "zh", theirLanguage: "en",
            turns: [
                turn(.remote, "# 1 is the plan", "第一是计划", at: 1_000),
                turn(.local, "好的", "Sure", at: 1_010),
            ]
        )
    }

    /// Feeds one complete translated utterance through the pre-3.8 path.
    private func say(_ model: SubtitleModel, _ transcript: String, _ translation: String,
                     from direction: SubtitleModel.Direction = .remote) {
        model.ingestForTesting(.transcriptComplete(transcript), from: direction, scope: model.runningScope)
        model.ingestForTesting(.translationComplete(translation), from: direction, scope: model.runningScope)
    }

    @Test func savedSessionsRoundTripThroughDisk() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "SessionHistoryTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SessionHistory(directory: directory)
        let record = sampleRecord()
        history.save(record, synchronously: true)

        #expect(SessionHistory.readAll(in: directory) == [record])

        history.delete(record.id)
        #expect(history.records.isEmpty)
    }

    /// A route change or a volume raised from zero restarts the sockets with
    /// the board preserved. That is the same session continuing, and must not
    /// split into two history entries; clearing the board is what starts a
    /// new one.
    @Test func internalRestartsKeepOneSessionAndClearingStartsAnother() {
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.beginForTesting(preserveTranscript: false)
            say(model, "Hello", "你好")
            model.stop(preserveRouteWatcher: true)

            model.beginForTesting()
            say(model, "Again", "又见面了")
            model.stop()

            #expect(model.history.records.count == 1)
            #expect(model.history.records.first?.turns.map(\.transcript) == ["Hello", "Again"])

            model.clearEntries()
            model.beginForTesting()
            say(model, "Next", "下一个")
            model.stop()

            #expect(model.history.records.count == 2)
            #expect(model.history.records.map(\.turns.count).sorted() == [1, 2])
        }
    }

    @Test func cancellingBeforeRouteValidationPreservesPreviousSession() {
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.scope = .remoteOnly
            model.beginForTesting(scope: .remoteOnly, preserveTranscript: false)
            say(model, "Hello", "你好")
            model.stop()
            guard let previous = model.boardRecord else { Issue.record("missing prior session"); return }
            model.scope = .localOnly
            model.loadCredentialsForTesting = { _ in .qwen(.init(apiKey: "", workspaceID: "")) }
            model.start()
            #expect(model.runningScope == .localOnly)
            #expect(model.boardRecord == previous)
            model.stop()
            #expect(!model.isRunning)
            #expect(model.runningScope == .remoteOnly)
            #expect(model.boardRecord == previous)
            #expect(model.history.records == [previous])
        }
    }

    @Test func newSessionDoesNotExtendThePreviousCallThroughTheIdleGap() async throws {
        var created: SubtitleModel?
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.beginForTesting(scope: .remoteOnly, preserveTranscript: false)
            say(model, "Hello", "你好")
            model.stop()
            model.provider = .openai
            model.scope = .localOnly
            model.inputDeviceUID = ""
            model.outputDeviceUID = ""
            created = model
        }
        let model = try #require(created)
        let previous = try #require(model.boardRecord)
        let started = LockedBox(false)
        model.loadCredentialsForTesting = { _ in
            .openai(.init(apiKey: "key", baseURL: "ws://127.0.0.1:1"))
        }
        model.resolveRouteForTesting = { _, _, _ in
            .init(input: nil, remote: nil, local: nil, snapshot: .init(input: nil, remote: nil, local: nil))
        }
        model.onAudioSessionStartForTesting = { started.withLock { $0 = true } }
        model.start()
        defer { model.stop() }
        await model.waitForStartupForTesting()
        try #require(started.current)
        #expect(model.liveSessionID != previous.id)
        #expect(model.history.records == [previous])
    }

    @Test func nothingIsSavedWhenHistoryIsOff() {
        SubtitleModel.withTemporaryDefaults {
            let model = SubtitleModel()
            model.savesHistory = false
            model.beginForTesting(preserveTranscript: false)
            say(model, "Hello", "你好")
            model.stop()
            #expect(model.history.records.isEmpty)
            // Export does not depend on the history being kept.
            #expect(model.boardRecord?.turns.count == 1)
        }
    }

    /// A board no real session filled — a preview, a test feed — never
    /// reaches the history.
    @Test func boardsWithoutASessionAreNotSaved() {
        let model = SubtitleModel()
        say(model, "Hello", "你好")
        model.clearEntries()
        #expect(model.history.records.isEmpty)
    }

    @Test func markdownQuotesTranslationsAndEscapesSpokenMarkup() {
        let record = sampleRecord()
        let markdown = SessionExport.markdown(record)
        #expect(markdown.hasPrefix("# "))
        #expect(markdown.contains("\\# 1 is the plan"))
        #expect(markdown.contains("> 第一是计划"))
        #expect(markdown.contains("> Sure"))
    }

    @Test func plainTurnsMatchTheClipboardLayout() {
        let record = sampleRecord()
        let first = record.turns[0]
        let expected = "[\(SessionExport.timeLabel(first.startedAt))] "
            + "\(first.direction.label)\n# 1 is the plan\n第一是计划"
        #expect(SessionExport.plainTurns(record.turns).hasPrefix(expected + "\n\n"))
    }

    @Test func wordExportIsAnOfficeDocument() throws {
        let data = try SessionExport.data(sampleRecord(), format: .word)
        // .docx is a zip container.
        #expect(data.prefix(2) == Data("PK".utf8))
    }
}

extension SessionHistoryTests {
    @Test(arguments: [false, true])
    func recordingCleanupRetriesOnlyAudioEvenBeforeHistoryLoads(beforeLoad: Bool) throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? files.removeItem(at: folder)
        }
        var session = sampleRecord()
        let original = SessionHistory(directory: folder)
        original.save(session, synchronously: true)
        let audio = SessionHistory.recordingURL(for: session.id, track: .local, in: folder)
        try Data([1, 2]).write(to: audio)
        // A new store has not yet merged the JSON it is reading. A retry
        // based on record(id:) alone would delete that file as well.
        let store = beforeLoad ? SessionHistory(directory: folder) : original
        if beforeLoad { #expect(store.record(id: session.id) == nil) }
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        store.deleteRecordings(for: session.id)
        #expect(store.needsRetry)
        #expect(files.fileExists(atPath: audio.path))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        if !beforeLoad {
            session.turns[0].transcript = "updated"
            store.save(session, synchronously: true)
            #expect(store.needsRetry)
            store.retry()
        }
        store.flush()
        #expect(!store.needsRetry)
        #expect(!files.fileExists(atPath: audio.path))
        #expect(SessionHistory.readAll(in: folder) == [session])

        // Successful cleanup still completes before this method returns.
        try Data([3, 4]).write(to: audio)
        store.deleteRecordings(for: session.id)
        #expect(!files.fileExists(atPath: audio.path))
        #expect(SessionHistory.readAll(in: folder) == [session])
    }

    @Test func unchangedSaveRecoversFromWriteFailureAndDeletionWinsOverRetry() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder)
        let store = SessionHistory(directory: folder)
        let session = sampleRecord()
        store.save(session, synchronously: true)
        #expect(store.needsRetry)
        try FileManager.default.removeItem(at: folder)
        store.save(session, synchronously: true)
        #expect(!store.needsRetry)
        #expect(SessionHistory.readAll(in: folder) == [session])
        var changed = session
        changed.turns[0].transcript = "update"
        store.save(changed)
        store.delete(session.id)
        store.retry()
        store.flush()
        #expect(!store.needsRetry)
        #expect(SessionHistory.readAll(in: folder).isEmpty)
    }

    @Test func terminationFlushHandlesAWriteWhoseCallbackIsPending() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder)
        let store = SessionHistory(directory: folder)
        let session = sampleRecord()
        store.save(session)
        store.flush()
        #expect(store.needsRetry)
        try FileManager.default.removeItem(at: folder)
        store.retry()
        store.flush()
        #expect(!store.needsRetry)
        #expect(SessionHistory.readAll(in: folder) == [session])
    }

    @Test func legacyTranscriptionHidesUnsolicitedTranslationsWithoutChangingSavedFile() throws {
        var record = sampleRecord()
        record.mode = .transcribe
        record.turns[1].isAgent = true
        record.turns.append(turn(.remote, "", "extra-only", at: 1_020))
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "legacy.json")
        let bytes = try JSONEncoder().encode(record)
        try bytes.write(to: url)
        let history = try #require(SessionHistory.readAll(in: directory).first)
        #expect(history.turns.map(\.translation) == ["", "Sure"])
        #expect(try Data(contentsOf: url) == bytes)
        for format in SessionExport.Format.allCases {
            let data = try SessionExport.data(record, format: format)
            let text = format == .word
                ? try NSAttributedString(data: data, options: [
                    .documentType: NSAttributedString.DocumentType.officeOpenXML
                ], documentAttributes: nil).string
                : String(decoding: data, as: UTF8.self)
            #expect(text.contains("1 is the plan") && text.contains("Sure"))
            #expect(!text.contains("第一是计划") && !text.contains("extra-only"))
        }
    }

    @Test func backgroundExportPreservesSpeakerAndFormatsAndSurfacesWriteErrors() async throws {
        var record = sampleRecord()
        record.turns[1].isAgent = true
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for format in SessionExport.Format.allCases {
            let url = directory.appending(path: "sample." + format.fileExtension)
            try await SessionExport.write(record, format: format, to: url)
            let bytes = try Data(contentsOf: url)
            if format == .word {
                #expect(bytes.starts(with: [0x50, 0x4b]))
                let contents = try NSAttributedString(
                    data: bytes, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML],
                    documentAttributes: nil
                ).string
                #expect(contents.contains(t("agent.label")))
                #expect(contents.contains("好的"))
                #expect(contents.contains("Sure"))
            } else {
                #expect(try bytes == SessionExport.data(record, format: format))
                #expect(String(decoding: bytes, as: UTF8.self).contains(t("agent.label")))
            }
        }
        do {
            try await SessionExport.write(record, format: .plainText, to: directory)
            Issue.record("The destination was a directory")
        } catch {
            #expect(FileManager.default.fileExists(atPath: directory.path))
        }
    }
}
