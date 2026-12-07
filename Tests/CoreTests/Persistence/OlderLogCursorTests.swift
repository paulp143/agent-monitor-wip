import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("OlderLogCursor")
struct OlderLogCursorTests {
    private func window(start: Int) -> SessionLogWindow {
        SessionLogWindow(records: [], skippedLines: 0, start: start, end: start + 10)
    }

    @Test("an untruncated tail has no cursor")
    func nilForUntruncatedTail() {
        let tail = SessionLogContents(records: [], skippedLines: 0, truncatedHead: false, headOffset: 0)
        #expect(OlderLogCursor(tail: tail) == nil)
    }

    @Test("a truncated tail without records has no cursor")
    func nilForEmptyTail() {
        let tail = SessionLogContents(records: [], skippedLines: 1, truncatedHead: true, headOffset: 40)
        #expect(OlderLogCursor(tail: tail) == nil)
    }

    @Test("a truncated tail with records starts at its head offset")
    func startsAtHeadOffset() throws {
        let record = AgentEventRecord(
            timestamp: Date(timeIntervalSince1970: 1_796_379_330),
            event: .userMessage(UserMessage(text: "hi"))
        )
        let tail = SessionLogContents(records: [record], skippedLines: 0, truncatedHead: true, headOffset: 40)
        let cursor = try #require(OlderLogCursor(tail: tail))
        #expect(cursor.offset == 40)
        #expect(cursor.olderWindows == 0)
        #expect(cursor.canLoadMore)
    }

    @Test("three older windows are the most")
    func capStopsAfterThreeWindows() throws {
        var cursor = try #require(OlderLogCursor(
            tail: SessionLogContents(
                records: [AgentEventRecord(
                    timestamp: Date(timeIntervalSince1970: 1_796_379_330),
                    event: .userMessage(UserMessage(text: "hi"))
                )],
                skippedLines: 0, truncatedHead: true, headOffset: 100
            )
        ))
        for _ in 0..<OlderLogCursor.maxOlderWindows {
            #expect(cursor.canLoadMore)
            cursor = try #require(cursor.advanced(by: window(start: 10)))
        }
        #expect(cursor.olderWindows == 3)
        #expect(!cursor.canLoadMore)
    }

    @Test("a window that starts at 0 ends the cursor")
    func advancedReturnsNilAtStart() {
        let cursor = OlderLogCursor(offset: 50, olderWindows: 0)
        #expect(cursor.advanced(by: window(start: 0)) == nil)
    }
}
