import Foundation
import Observation
import Synchronization
import os

/// The sessions kept after the board has moved on, newest first.
///
/// One JSON file per session, named by its id, so saving a session rewrites
/// only that session and deleting one is deleting a file. The list is held
/// in memory in full: it is text, and a history pane that has to fetch each
/// transcript before it can show it is slower to read than one that already
/// has it.
///
/// A `nil` directory keeps everything in memory — the default for a model
/// built by a test or a preview, which must never write into the real app's
/// history.
@MainActor
@Observable
final class SessionHistory {
    private(set) var records: [SessionRecord] = []
    /// False until the first read of the directory has come back, so the
    /// history pane can tell "no history" from "not loaded yet".
    private(set) var isLoaded = false

    @ObservationIgnored let directory: URL?
    private nonisolated final class Write: Sendable {
        let result = Mutex<Bool?>(nil)
    }
    /// The transcript and audio-only cleanup have independent lifetimes.
    /// Retrying the latter must never infer a JSON deletion from an empty
    /// in-memory history, including while the initial load is in flight.
    private nonisolated enum Target: Hashable, Sendable {
        case session(UUID)
        case recordings(UUID)
    }
    @ObservationIgnored private var operations: [Target: Write] = [:]
    @ObservationIgnored private var deletedDuringLoad = Set<UUID>()
    private var failedOperations = Set<Target>()
    var needsRetry: Bool { !failedOperations.isEmpty }

    init(directory: URL?) {
        self.directory = directory
        guard let directory else {
            isLoaded = true
            return
        }
        // Reading every file can take a moment on a long history; keep it
        // off the main actor so the window opens without waiting for it.
        Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                Self.readAll(in: directory)
            }.value
            guard let self else { return }
            // A session saved while the load was in flight is newer than
            // anything on disk for the same id.
            let saved = Set(self.records.map(\.id)).union(self.deletedDuringLoad)
            self.deletedDuringLoad.removeAll()
            self.records = Self.sorted(self.records + loaded.filter { !saved.contains($0.id) })
            self.isLoaded = true
        }
    }

    /// `~/Library/Application Support/<bundle id>/Sessions`.
    static var defaultDirectory: URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        let bundleID = Bundle.main.bundleIdentifier ?? "Verelay"
        return support
            .appending(path: bundleID, directoryHint: .isDirectory)
            .appending(path: "Sessions", directoryHint: .isDirectory)
    }

    func record(id: SessionRecord.ID) -> SessionRecord? {
        records.first { $0.id == id }
    }

    /// Inserts or replaces the session with this id. The live session is
    /// saved repeatedly as it grows, always under the same id.
    ///
    /// `synchronously` is for app termination, where a write handed to a
    /// background task would be cut off with the process.
    func save(_ record: SessionRecord, synchronously: Bool = false) {
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            if records[index] == record {
                guard synchronously || failedOperations.contains(.session(record.id)) else { return }
            } else {
                records[index] = record
            }
        } else {
            records = Self.sorted(records + [record])
        }
        persist(.session(record.id), record: record, synchronously: synchronously)
    }

    func delete(_ id: SessionRecord.ID) {
        records.removeAll { $0.id == id }
        if !isLoaded { deletedDuringLoad.insert(id) }
        persist(.session(id))
    }

    /// Only the latest write or deletion may change the retry state. A retry
    /// consults the current history, so it cannot recreate a deleted record.
    private func persist(_ target: Target, record: SessionRecord? = nil, synchronously: Bool = false) {
        guard let directory else { return }
        if case .session(let id) = target, record == nil {
            // Deleting the whole session subsumes any earlier audio cleanup.
            operations[.recordings(id)] = nil
            failedOperations.remove(.recordings(id))
        }
        let revision = Write()
        operations[target] = revision
        let apply: @Sendable () -> Bool = {
            switch target {
            case .recordings(let id):
                return Self.removeFiles(for: id, in: directory, includingTranscript: false)
            case .session(let id):
                if let record { return Self.write(record, in: directory) }
                return Self.removeFiles(for: id, in: directory, includingTranscript: true)
            }
        }
        if synchronously {
            completed(target, revision: revision, success: Self.disk.sync(execute: apply))
        } else {
            Self.disk.async { [weak self] in
                let success = apply()
                revision.result.withLock { $0 = success }
                Task { @MainActor [weak self] in
                    self?.completed(target, revision: revision, success: success)
                }
            }
        }
    }

    private func completed(_ target: Target, revision: Write, success: Bool) {
        guard operations[target] === revision else { return }
        operations[target] = nil
        if success { failedOperations.remove(target) } else { failedOperations.insert(target) }
    }

    func retry() { retry(synchronously: false) }

    private func retry(synchronously: Bool) {
        for target in failedOperations {
            switch target {
            case .session(let id):
                persist(target, record: record(id: id), synchronously: synchronously)
            case .recordings:
                persist(target, synchronously: synchronously)
            }
        }
    }

    /// Wait for writes already accepted before termination, including the
    /// last asynchronous save of a board that is now sealed.
    func flush() {
        Self.disk.sync {}
        // A completed disk operation may still have its main-actor callback
        // pending while the app is terminating.
        for (target, op) in operations {
            if let result = op.result.withLock({ $0 }) {
                completed(target, revision: op, success: result)
            }
        }
        retry(synchronously: true)
    }

    /// The session's audio, one file per track that sounded.
    func recordings(for id: SessionRecord.ID) -> [URL] {
        guard let directory else { return [] }
        return SessionRecorder.Track.allCases
            .map { Self.recordingURL(for: id, track: $0, in: directory) }
            .filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    /// Removes the audio alone, for a recording whose session never made it
    /// into the history — it would otherwise sit there with nothing to list it.
    func deleteRecordings(for id: SessionRecord.ID) {
        persist(.recordings(id), synchronously: true)
    }

    func deleteAll(except kept: SessionRecord.ID? = nil) {
        let doomed = records.map(\.id).filter { $0 != kept }
        records.removeAll { $0.id != kept }
        if !isLoaded { deletedDuringLoad.formUnion(doomed) }
        for id in doomed { persist(.session(id)) }
    }

    // MARK: - disk

    /// One at a time and in order: an autosave must not land after the save
    /// that ends the session, nor after the session was deleted.
    private nonisolated static let disk = DispatchQueue(
        label: "com.ikuyu.verelay.history", qos: .utility
    )

    private nonisolated static let log = Logger(
        subsystem: "com.ikuyu.verelay", category: "history"
    )

    private nonisolated static func file(for id: UUID, in directory: URL) -> URL {
        directory.appending(path: id.uuidString + ".json", directoryHint: .notDirectory)
    }

    nonisolated static func recordingURL(
        for id: UUID, track: SessionRecorder.Track, in directory: URL
    ) -> URL {
        directory.appending(path: "\(id.uuidString)-\(track.rawValue).m4a",
                            directoryHint: .notDirectory)
    }

    private nonisolated static func removeFiles(
        for id: UUID, in directory: URL, includingTranscript: Bool
    ) -> Bool {
        func remove(_ url: URL) -> Bool {
            do {
                try FileManager.default.removeItem(at: url)
                return true
            } catch CocoaError.fileNoSuchFile {
                return true
            } catch {
                log.error("session file deletion failed: \(error.localizedDescription)")
                return false
            }
        }
        // Continue cleaning other tracks if one is locked. Keep the index
        // until all the recordings have been removed.
        var removed = true
        for track in SessionRecorder.Track.allCases {
            if !remove(recordingURL(for: id, track: track, in: directory)) { removed = false }
        }
        guard removed, includingTranscript else { return removed }
        return remove(file(for: id, in: directory))
    }

    private nonisolated static func sorted(_ records: [SessionRecord]) -> [SessionRecord] {
        records.sorted { $0.startedAt > $1.startedAt }
    }

    private nonisolated static func write(_ record: SessionRecord, in directory: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(record)
            try data.write(to: file(for: record.id, in: directory), options: .atomic)
            return true
        } catch {
            log.error("session save failed: \("\(error)", privacy: .public)")
            return false
        }
    }

    nonisolated static func readAll(in directory: URL) -> [SessionRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        let decoder = JSONDecoder()
        let records = files
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> SessionRecord? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(SessionRecord.self, from: data).forPresentation
            }
        return sorted(records)
    }
}
