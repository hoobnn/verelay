import Foundation
import OSLog

/// Trace points along the capture → resample → socket → subtitle chain.
///
/// The chain crosses a Core Audio IO thread, a URLSession queue and the main
/// actor, and a break anywhere in it looks identical from the UI: the status
/// says subtitling and the board stays empty. These categories exist so the
/// live log says which hop stopped.
///
/// Each line goes to two places: the unified log, readable after the fact with
///     log stream --predicate 'subsystem == "com.ikuyu.verelay"' --level info
/// and `LogStore`, which the app's own log pane reads live. `OSLogStore` could
/// have served the pane too, but it is polled and rate-limited — a ring buffer
/// written at the call site is both cheaper and immediate.
nonisolated enum BridgeLog {
    private static let subsystem = "com.ikuyu.verelay"

    /// Call detection: whether the audio daemon is seen going active.
    static let call = BridgeLogger(subsystem: subsystem, category: .call)
    /// Tap creation and the buffers it delivers.
    static let tap = BridgeLogger(subsystem: subsystem, category: .tap)
    /// Resampling and the bytes handed to the socket.
    static let audio = BridgeLogger(subsystem: subsystem, category: .audio)
    /// WebSocket lifecycle and the events coming back.
    static let socket = BridgeLogger(subsystem: subsystem, category: .socket)
}

/// One trace category, and the labels the log pane filters on.
nonisolated enum LogCategory: String, CaseIterable, Identifiable, Sendable {
    case call
    case tap
    case audio
    case socket

    var id: String { rawValue }
}

nonisolated enum LogLevel: String, Comparable, Sendable {
    case info
    case notice
    case error

    private var rank: Int {
        switch self {
        case .info: return 0
        case .notice: return 1
        case .error: return 2
        }
    }

    static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// A logger that writes each line to the unified log *and* to `LogStore`.
///
/// It takes a `String` rather than `OSLogMessage` so the rendered
/// text is available to the app: `OSLogMessage` is opaque by design, and the
/// only way to read a line back would be to query the log store for it.
///
/// Every line is public, in the unified log too: never log a credential or
/// what was said.
nonisolated struct BridgeLogger: Sendable {
    private let logger: Logger
    private let category: LogCategory

    init(subsystem: String, category: LogCategory) {
        self.logger = Logger(subsystem: subsystem, category: category.rawValue)
        self.category = category
    }

    func info(_ message: String) {
        emit(message, level: .info)
    }

    func notice(_ message: String) {
        emit(message, level: .notice)
    }

    func error(_ message: String) {
        emit(message, level: .error)
    }

    private func emit(_ message: String, level: LogLevel) {
        switch level {
        case .info: logger.info("\(message, privacy: .public)")
        case .notice: logger.notice("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        }
        LogStore.shared.append(category: category, level: level, message: message)
    }
}

/// The lines behind the app's log pane: a bounded ring the UI observes.
///
/// Writes arrive from the Core Audio IO thread and the URLSession queue, so
/// the buffer is guarded by a lock and the hop to the main actor is batched —
/// a flush every 200 ms rather than a main-actor task per line, which at 48 kHz
/// would be hundreds of hops a second.
nonisolated final class LogStore: @unchecked Sendable {
    static let shared = LogStore()

    /// One rendered line.
    struct Line: Identifiable, Sendable, Equatable {
        let id: UInt64
        let date: Date
        let category: LogCategory
        let level: LogLevel
        let message: String
    }

    /// Enough to cover a long call without letting a chatty socket grow the
    /// buffer without bound.
    private static let capacity = 2000

    private let lock = NSLock()
    private var buffer: [Line?] = Array(repeating: nil, count: capacity)
    private var bufferStart = 0
    private var bufferCount = 0
    private var pending: [Line] = []
    private var nextID: UInt64 = 0
    private var isFlushScheduled = false

    /// Called on the main actor whenever new lines have accumulated.
    @MainActor var onAppend: (([Line]) -> Void)?

    private init() {}

    func append(category: LogCategory, level: LogLevel, message: String) {
        lock.lock()
        let line = Line(id: nextID, date: Date(), category: category,
                        level: level, message: message)
        nextID += 1
        let index = (bufferStart + bufferCount) % Self.capacity
        buffer[index] = line
        if bufferCount < Self.capacity {
            bufferCount += 1
        } else {
            bufferStart = (bufferStart + 1) % Self.capacity
        }
        pending.append(line)
        let shouldSchedule = !isFlushScheduled
        if shouldSchedule { isFlushScheduled = true }
        lock.unlock()

        guard shouldSchedule else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            self.flush()
        }
    }

    @MainActor
    private func flush() {
        lock.lock()
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        isFlushScheduled = false
        lock.unlock()

        guard !batch.isEmpty else { return }
        onAppend?(batch)
    }

    /// Everything still in the ring, for a pane that opens mid-session.
    func snapshot() -> [Line] {
        lock.lock(); defer { lock.unlock() }
        return (0..<bufferCount).compactMap {
            buffer[(bufferStart + $0) % Self.capacity]
        }
    }

    func clear() {
        lock.lock()
        buffer = Array(repeating: nil, count: Self.capacity)
        bufferStart = 0
        bufferCount = 0
        pending.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}
