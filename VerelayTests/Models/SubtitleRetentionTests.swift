import Foundation
import Testing
@testable import Verelay

// These large fixtures share the main actor with live playback and file
// cancellation tests. Deliver them in batches, like the real event stream.
@MainActor @Suite(.serialized)
struct SubtitleRetentionTests {
    private func event(_ id: String, _ payload: TranslationEvent,
                       response: String? = nil, ms: Int? = nil) -> TranslationEvent {
        .identified(.init(streamID: "call", itemID: id, responseID: response, audioMS: ms), payload)
    }

    @Test func thousandsOfUntranslatedBlankFinalsPreserveTheEntireVisibleWindow() async throws {
        let board = SubtitleBoard(mode: .translate)
        let spoken = (0..<250).map { "line \($0)" }
        for text in spoken { board.apply(.translationComplete(text), from: .local) }
        board.apply(event("old", .speechStarted), from: .remote)
        let released = { [weak old = board.entries.last] in old == nil }
        board.apply(event("old", .transcriptComplete("")), from: .remote)
        for index in 0..<5_000 {
            if index.isMultiple(of: 100) { await Task.yield() }
            let key = "\(index)"
            if index.isMultiple(of: 10) { board.apply(event(key, .speechStarted), from: .remote) }
            board.apply(event(key, .transcriptComplete(index.isMultiple(of: 2) ? "" : " \n\u{200B}")), from: .remote)
            board.apply(event(key, .transcriptComplete("")), from: .remote)
        }
        #expect(released())
        #expect(board.entries.count == spoken.count && board.entryCount == spoken.count)
        #expect(board.turns.map(\.translation) == spoken)
        #expect(board.visibleEntries.map(\.entry.translation) == spoken)

        board.apply(event("4600", .translationComplete("expired")), from: .remote)
        #expect(board.entryCount == spoken.count)
        board.apply(event("4998", .translationComplete("late")), from: .remote)
        let last = try #require(board.entries.last)
        #expect(last.translation == "late" && last.sourceComplete && last.isComplete)
        #expect(board.entryCount == spoken.count + 1)
    }

    @Test func reverseOrderCorrectionsAndLateLinksRestoreTheSourcePosition() throws {
        let board = SubtitleBoard(mode: .translate)
        board.apply(event("a", .speechStarted, ms: 12), from: .local)
        let first = try #require(board.entries.first)
        board.apply(event("a", .speechStopped, ms: 53), from: .local)
        board.apply(event("a", .transcriptComplete("")), from: .local)
        board.apply(event("a", .translationComplete("")), from: .local)
        board.apply(.translationComplete("one"), from: .remote)
        board.apply(event("b", .transcriptComplete("")), from: .local)
        board.apply(event("y", .itemLinked(output: "y", source: "b")), from: .local)
        board.apply(.translationComplete("two"), from: .remote)
        #expect(board.entries.count == 2 && board.visibleEntries.last?.continuesRun == true)

        board.apply(event("y", .translationComplete("乙")), from: .local)
        board.apply(event("b", .transcriptComplete("B")), from: .local)
        board.apply(event("x", .translationComplete("甲"), response: "ra"), from: .local)
        board.apply(.identified(.init(streamID: "call", responseID: "ra"), .responseFinished("completed")),
                    from: .local)
        board.apply(event("x", .itemLinked(output: "x", source: "a")), from: .local)
        board.apply(event("a", .transcriptComplete("A")), from: .local)
        board.apply(event("a", .transcriptComplete("")), from: .local)
        #expect(board.entries.first === first)
        #expect(first.speechStartMS == 12 && first.speechEndMS == 53 && first.responseStatus == "completed")
        #expect(board.turns.map(\.translation) == ["甲", "one", "乙", "two"])
        #expect(board.entries.map(\.transcript) == ["A", "", "B", ""])
        #expect(board.entries.map(\.startsNewSpeaker) == [false, true, true, true])
        #expect(board.entries.allSatisfy(\.isComplete) && board.entryCount == 4)
    }

    @Test func emptyFinalsDoNotConsumeTheSlotsOfUnfinishedSpokenTurns() async {
        let board = SubtitleBoard(mode: .translate)
        board.apply(event("first", .transcriptComplete("first")), from: .local)
        var expected = ["第一"]
        for index in 0..<1_200 {
            if index.isMultiple(of: 100) { await Task.yield() }
            if index == 350 {
                board.apply(event("middle", .transcriptComplete("middle")), from: .local)
                expected.append("中间")
            }
            board.apply(event("quiet-\(index)", .transcriptComplete("")), from: .remote)
            board.apply(event("\(index)", .transcriptComplete("line \(index)")), from: .remote)
            board.apply(event("\(index)", .translationComplete("译文 \(index)")), from: .remote)
            board.apply(event("quiet-\(index)", .transcriptComplete("")), from: .remote)
            expected.append("译文 \(index)")
        }
        board.apply(event("middle", .translationComplete("中间")), from: .local)
        board.apply(event("first", .translationComplete("第一")), from: .local)
        #expect(board.entries.count <= 500)
        #expect(board.entryCount == expected.count)
        #expect(board.turns.map(\.translation) == expected)
        #expect(board.visibleEntries.map(\.entry.translation) == Array(expected.suffix(250)))
    }

    @Test func silentAliasesExpireTogetherAndClearForgetsPendingItems() async {
        let board = SubtitleBoard(mode: .translate)
        for index in 0..<1_500 {
            if index.isMultiple(of: 100) { await Task.yield() }
            let source = "s\(index)", output = "x\(index)", response = "r\(index)"
            board.apply(event(source, .transcriptComplete("")), from: .remote)
            board.apply(event(output, .itemLinked(output: output, source: source)), from: .remote)
            board.apply(event(output, .translationComplete(""), response: response), from: .remote)
            board.apply(.identified(.init(streamID: "call", responseID: response), .responseFinished("completed")),
                        from: .remote)
        }
        board.apply(event("x1300", .translationComplete("expired output")), from: .remote)
        board.apply(event("s1300", .transcriptComplete("expired source")), from: .remote)
        board.apply(event("late", .itemLinked(output: "late", source: "s1300")), from: .remote)
        board.apply(event("late", .translationComplete("linked too late")), from: .remote)
        board.apply(event("orphan", .translationComplete("early output")), from: .remote)
        board.apply(event("orphan", .itemLinked(output: "orphan", source: "s1300")), from: .remote)
        #expect(board.entries.isEmpty && board.entryCount == 0 && board.turns.isEmpty)
        board.apply(event("x1499", .translationComplete("late output")), from: .remote)
        #expect(board.entries.first?.responseStatus == "completed" && board.entryCount == 1)

        board.clear()
        board.apply(event("x1300", .translationComplete("new session")), from: .remote)
        #expect(board.turns.map(\.translation) == ["new session"])
        #expect(board.entries.first?.sourceComplete == false)
    }

    @Test func oneSilentSourceCannotKeepEveryOutputAndResponseAlive() async {
        let board = SubtitleBoard(mode: .translate)
        board.apply(event("source", .transcriptComplete("")), from: .remote)
        for index in 0..<2_500 {
            if index.isMultiple(of: 100) { await Task.yield() }
            let output = "o\(index)"
            board.apply(event(output, .itemLinked(output: output, source: "source")), from: .remote)
            board.apply(event(output, .translationComplete(""), response: "r\(index)"), from: .remote)
        }
        board.apply(event("o0", .translationComplete("expired")), from: .remote)
        board.apply(.identified(.init(streamID: "call", responseID: "r0"), .responseFinished("cancelled")),
                    from: .remote)
        #expect(board.entries.isEmpty && board.entryCount == 0)
        board.apply(event("o2499", .translationComplete("latest")), from: .remote)
        #expect(board.turns.map(\.translation) == ["latest"])
        #expect(board.entries.first?.responseStatus == nil)
        board.apply(.identified(.init(streamID: "call", responseID: "r2499"), .responseFinished("completed")),
                    from: .remote)
        #expect(board.entries.first?.responseStatus == "completed")
    }

    @Test func pruningSilentSourcesKeepsAnEarlyResponseStatusForItsFirstItem() {
        let board = SubtitleBoard(mode: .translate)
        for index in 0..<128 {
            board.apply(event("quiet-\(index)", .transcriptComplete("")), from: .remote)
        }
        board.apply(.identified(.init(streamID: "call", responseID: "r"), .responseFinished("completed")),
                    from: .remote)
        board.apply(event("source", .transcriptComplete("")), from: .remote)
        board.apply(event("out", .itemLinked(output: "out", source: "source")), from: .remote)
        board.apply(event("out", .translation("late"), response: "r"), from: .remote)
        #expect(board.entryCount == 1 && board.entries.first?.isComplete == true)
        #expect(board.entries.first?.responseStatus == "completed")
    }

    @Test func missingEveryTranslationStillArchivesTheSpokenTranscript() async {
        let board = SubtitleBoard(mode: .translate)
        let spoken = (0..<2_000).map { "line \($0)" }
        for (index, line) in spoken.enumerated() {
            if index.isMultiple(of: 100) { await Task.yield() }
            board.apply(event("\(index)", .transcriptComplete(line)), from: .remote)
        }
        board.apply(event("0", .translationComplete("expired")), from: .remote)
        board.apply(event("1999", .translationComplete("last")), from: .remote)
        board.finishServerEntries(.remote, status: "interrupted")
        #expect(board.entries.count <= 500 && board.entryCount == spoken.count)
        let complete = board.entries.allSatisfy(\.isComplete)
        #expect(complete)
        let turns = board.turns
        #expect(turns.map(\.transcript) == spoken)
        #expect(turns.first?.translation == "" && turns.last?.translation == "last")
        #expect(board.visibleEntries.map(\.entry.transcript) == Array(spoken.suffix(250)))
    }
}
