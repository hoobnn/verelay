import Foundation
import Network
import Testing
@testable import Verelay

/// The two protocols sharing this transport wrap PCM differently. Including
/// the session ID makes accidental replay of an encoded old frame observable.
private nonisolated final class SocketFixture: TranslationSocketDelegate, @unchecked Sendable {
    let url: URL
    let socket: TranslationSocket
    let failures = LockedBox<[String]>([])
    let setupIDs = LockedBox<[String]>([])

    init(_ url: URL, finishTimeout: TimeInterval = 1, dormantAfter: TimeInterval = 10) {
        self.url = url
        socket = TranslationSocket(options: .init(
            service: "fixture", replayBudgetBytes: 6,
            handshakeTimeout: 3, dormantAfter: dormantAfter,
            finishTimeout: finishTimeout, refusalAdvice: ""
        ), label: "socket-test")
        socket.delegate = self
    }

    func socketRequest() -> URLRequest? { URLRequest(url: url) }
    func socketOpeningFrame(sessionID: String) -> URLSessionWebSocketTask.Message {
        setupIDs.withLock { $0.append(sessionID) }
        return .string("setup")
    }
    func socketFrame(audio: Data, sessionID: String) -> URLSessionWebSocketTask.Message {
        .string(sessionID + "/" + String(decoding: audio, as: UTF8.self))
    }
    func socketReceived(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .string(let text) where text.contains("ready"): socket.sessionStarted()
        case .string(let text) where text.contains("finished"): socket.sessionFinished()
        default: break
        }
    }
    func socketWillDrop() {}
    func socketFailed(_ message: String) {
        #expect(socket.isFailed)
        failures.withLock { $0.append(message) }
    }
}

struct TranslationSocketTests {
    @Test func bufferKeepsOneByteBudgetAcrossBacklogRolloverAndOversizedInput() {
        var buffer = TranslationAudioBuffer(budget: 256)
        for sample in 0..<512 {
            buffer.append(Data(repeating: UInt8(truncatingIfNeeded: sample), count: 2))
            #expect(buffer.bytes <= buffer.budget)
        }
        #expect(buffer.bytes == 256)
        #expect(buffer.discardedBytes == 768)
        for sample in 128..<256 {
            #expect(buffer.popFirst() == Data(repeating: UInt8(sample), count: 2))
        }
        #expect(buffer.popFirst() == nil)
        #expect(buffer.bytes == 0)
        let latest = Data(0...255)
        let clipped = buffer.append(Data(count: 200) + latest)
        #expect(clipped)
        #expect(buffer.bytes == buffer.budget)
        #expect(buffer.popFirst() == latest)
        #expect(buffer.discardedBytes == 968)
        buffer.removeAll()
        #expect(buffer.discardedBytes == 0)
    }

    @Test func handshakeNeedsExplicitSetupConfirmation() async throws {
        let received = LockedBox<[String]>([])
        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                received.withLock { $0.append(text) }
                LoopbackWebSocketServer.send(conn, json: ["created": true], binary: false)
            }
        }
        defer { server.stop() }
        let fixture = SocketFixture(server.url)
        let socket = fixture.socket
        defer { socket.close() }
        socket.connect()
        socket.queue.sync { socket.send(audio: Data(count: 3_200)) }
        #expect(await socket.waitUntilReady(timeout: 5) == false)
        #expect(received.current == ["setup"])
        #expect(fixture.failures.current.count == 1)
        #expect(fixture.failures.current.first?.contains("timed out") == true)
        #expect(fixture.failures.current.first?.contains("100 ms") == true)
        #expect(fixture.failures.current.first?.contains("[socket-test]") == true)
    }

    @Test func reconnectWithAQueuedTailCannotSleepOrRetryUnconfirmedSetupForever() async throws {
        let server = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if index == 0, text == "setup" {
                    LoopbackWebSocketServer.send(conn, json: ["ready": true], binary: false)
                }
            }
        }
        defer { server.stop() }
        // The first loopback handshake must succeed, even on a cold CI runner.
        // Only the three recovery attempts are intentionally left unanswered.
        let fixture = SocketFixture(server.url, dormantAfter: 0)
        let socket = fixture.socket
        defer { socket.close() }
        socket.connect()
        try #require(await socket.waitUntilReady(timeout: 5))
        socket.queue.sync {
            socket.drop(reason: "forced idle drop")
            socket.send(audio: Data(count: 3_200))
        }
        // Three 3 s setup deadlines, plus backoff and scheduler headroom.
        try #require(await waitUntil(timeout: .seconds(15)) { !fixture.failures.current.isEmpty })
        #expect(fixture.setupIDs.current.count == 4)
        #expect(fixture.failures.current.count == 1)
        #expect(fixture.failures.current.first?.contains("100 ms") == true)
        #expect(socket.isFailed)
    }

    @Test func replayStartsWithUnsentPCMAndUsesTheNewSession() async throws {
        let gotAA = DispatchSemaphore(value: 0)
        let received = LockedBox<[String]>([])
        let server = try await LoopbackWebSocketServer { index, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text == "setup" {
                    LoopbackWebSocketServer.send(conn, json: ["ready": true], binary: false)
                } else {
                    received.withLock { $0.append(text) }
                    if index == 0 && text.hasSuffix("/AA") { gotAA.signal() }
                }
            }
        }
        defer { server.stop() }
        let fixture = SocketFixture(server.url)
        let socket = fixture.socket
        defer { socket.close() }
        socket.connect()
        try #require(await socket.waitUntilReady(timeout: 3))
        let delivered = socket.queue.sync {
            for token in ["AA", "BB", "CC"] { socket.send(audio: Data(token.utf8)) }
            // AA reached the server but its completion cannot advance to BB
            // while this block still owns the socket's queue.
            guard gotAA.wait(timeout: .now() + 3) == .success else { return false }
            socket.drop(reason: "forced drop")
            socket.send(audio: Data("DD".utf8))
            return true
        }
        try #require(delivered)
        try #require(await waitUntil { received.current.last?.hasSuffix("/DD") == true })
        let ids = fixture.setupIDs.current
        try #require(ids.count == 2)
        #expect(ids[0] != ids[1])
        #expect(received.current == [ids[0] + "/AA", ids[1] + "/BB", ids[1] + "/CC", ids[1] + "/DD"])
    }

    @Test func concurrentFinishUsesOneCloseFrameAndARealAcknowledgement() async throws {
        let frames = LockedBox<[String]>([])
        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text == "setup" {
                    LoopbackWebSocketServer.send(conn, json: ["ready": true], binary: false)
                } else {
                    frames.withLock { $0.append(text) }
                    if text == "close" {
                        LoopbackWebSocketServer.send(conn, json: ["finished": true], binary: false)
                    }
                }
            }
        }
        defer { server.stop() }
        let fixture = SocketFixture(server.url)
        let socket = fixture.socket
        defer { socket.close() }
        socket.connect()
        try #require(await socket.waitUntilReady(timeout: 3))
        socket.queue.sync {
            for token in ["AA", "BB", "CC"] { socket.send(audio: Data(token.utf8)) }
        }
        async let first: Void = socket.finish { _ in .string("close") }
        async let second: Void = socket.finish { _ in .string("close") }
        _ = await (first, second)
        #expect(frames.current.map { String($0.split(separator: "/").last!) } == ["AA", "BB", "CC", "close"])
        #expect(fixture.failures.current.isEmpty)
    }

    @Test(arguments: [false, true])
    func finishRequiresConfirmationUnlessCancelled(cancel: Bool) async throws {
        let sawClose = LockedBox(false)
        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text == "setup" {
                    LoopbackWebSocketServer.send(conn, json: ["ready": true], binary: false)
                } else if text == "close" { sawClose.withLock { $0 = true } }
            }
        }
        defer { server.stop() }
        let fixture = SocketFixture(server.url, finishTimeout: cancel ? 5 : 0.3)
        let socket = fixture.socket
        defer { socket.close() }
        socket.connect()
        try #require(await socket.waitUntilReady(timeout: 3))
        let finishing = Task { await socket.finish { _ in .string("close") } }
        try #require(await waitUntil { sawClose.current })
        if cancel { finishing.cancel() }
        await finishing.value
        #expect(fixture.failures.current.count == (cancel ? 0 : 1))
        #expect(await socket.waitUntilReady(timeout: 0.1) == false)
    }
}

extension TranslationSocketTests {
    @Test func earlierOverflowStillDeliversTheRetainedTailBeforeReportingLoss() async throws {
        let frames = LockedBox<[String]>([])
        let server = try await LoopbackWebSocketServer { _, conn in
            LoopbackWebSocketServer.receiveText(conn) { text in
                if text == "setup" {
                    LoopbackWebSocketServer.send(conn, json: ["ready": true], binary: false)
                } else {
                    frames.withLock { $0.append(String(text.split(separator: "/").last!)) }
                    if text == "close" {
                        LoopbackWebSocketServer.send(conn, json: ["finished": true], binary: false)
                    }
                }
            }
        }
        defer { server.stop() }
        let fixture = SocketFixture(server.url)
        let socket = fixture.socket
        defer { socket.close() }
        socket.connect()
        try #require(await socket.waitUntilReady(timeout: 3))
        // One frame larger than the budget still has a useful six-byte tail.
        socket.queue.sync { socket.send(audio: Data("AABBCCDD".utf8)) }
        await socket.finish { _ in .string("close") }
        #expect(frames.current == ["BBCCDD", "close"])
        #expect(fixture.failures.current.count == 1)
        #expect(fixture.failures.current.first?.contains("dropped") == true)
    }
}
