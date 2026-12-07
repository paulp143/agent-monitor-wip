import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("TranscriptFeed")
struct TranscriptFeedTests {
    private func record(_ text: String) -> AgentEventRecord {
        AgentEventRecord(timestamp: Date(timeIntervalSince1970: 0), event: .userMessage(UserMessage(text: text)))
    }

    private func texts(_ feed: TranscriptFeed) -> [String] {
        (feed.transcript?.items ?? []).compactMap { item in
            if case .user(_, let text, _, _, _) = item { text } else { nil }
        }
    }

    @Test("a record that arrives while the transcript loads is applied after the load")
    func recordDuringLoadIsApplied() {
        var feed = TranscriptFeed()
        feed.beginLoad()

        feed.receive(record("live"), sequence: 2)
        feed.finishLoad([record("logged")], sequence: 1)

        #expect(texts(feed) == ["logged", "live"])
        #expect(feed.loadedSequence == 2)
    }

    @Test("a record with sequence at or below the loaded sequence is ignored")
    func recordAtOrBelowLoadedIsIgnored() {
        var feed = TranscriptFeed()
        feed.beginLoad()
        feed.receive(record("buffered old"), sequence: 1)
        feed.finishLoad([record("one"), record("two")], sequence: 2)

        feed.receive(record("already logged"), sequence: 2)
        feed.receive(record("new"), sequence: 3)

        #expect(texts(feed) == ["one", "two", "new"])
        #expect(feed.loadedSequence == 3)
    }

    @Test("a record for an unloaded session is not applied")
    func recordForUnloadedSessionIsNotApplied() {
        var feed = TranscriptFeed()

        feed.receive(record("no load requested"), sequence: 1)
        #expect(feed.transcript == nil)

        feed.beginLoad()
        feed.finishLoad([], sequence: 0)
        #expect(texts(feed).isEmpty)
    }

    private func call(_ id: String) -> AgentEventRecord {
        AgentEventRecord(
            timestamp: Date(timeIntervalSince1970: 0),
            event: .toolCall(ToolCall(id: id, name: "Read", input: .object([:])))
        )
    }

    private func result(_ id: String) -> AgentEventRecord {
        AgentEventRecord(
            timestamp: Date(timeIntervalSince1970: 0),
            event: .toolResult(ToolResult(toolCallId: id, content: .string("ok"), isError: false))
        )
    }

    private func isTool(_ item: TranscriptItem) -> Bool {
        if case .tool = item { true } else { false }
    }

    @Test("older records are put in front of the loaded ones")
    func prependPutsOlderTextsFirst() {
        var feed = TranscriptFeed()
        feed.beginLoad()
        feed.finishLoad([record("c")], sequence: 1, keepRecords: true)
        feed.prependOlder([record("a"), record("b")])
        #expect(texts(feed) == ["a", "b", "c"])
    }

    @Test("without kept records an older window is ignored")
    func prependWithoutKeptRecordsIsIgnored() {
        var feed = TranscriptFeed()
        feed.beginLoad()
        feed.finishLoad([record("c")], sequence: 1)
        #expect(feed.prependOlder([record("a")]) == nil)
        #expect(texts(feed) == ["c"])
    }

    @Test("a result in the loaded records is attached to its call in the older records")
    func prependAttachesToolResultToOlderCall() {
        var feed = TranscriptFeed()
        feed.beginLoad()
        feed.finishLoad([result("t1")], sequence: 1, keepRecords: true)
        feed.prependOlder([call("t1")])
        let items = feed.transcript?.items ?? []
        #expect(items.count == 1)
        guard case .tool(_, _, let toolResult) = items.first else {
            Issue.record("expected one tool item")
            return
        }
        #expect(toolResult != nil)
        #expect(!items.contains { if case .diagnostics = $0 { true } else { false } })
    }

    @Test("prepending gives the same transcript as folding all records at once")
    func prependEqualsFullFold() {
        let all = [record("r0"), call("t1"), result("t1"), record("r3"), call("t2"), result("t2")]
        var feed = TranscriptFeed()
        feed.beginLoad()
        feed.finishLoad(Array(all[3...]), sequence: 6, keepRecords: true)
        feed.prependOlder(Array(all[..<3]))
        var full = Transcript()
        for record in all { full.append(record) }
        #expect(feed.transcript == full)
    }

    @Test("prepending keeps the loaded sequence")
    func prependKeepsLoadedSequence() {
        var feed = TranscriptFeed()
        feed.beginLoad()
        feed.finishLoad([record("c")], sequence: 4, keepRecords: true)
        feed.prependOlder([record("a")])
        #expect(feed.loadedSequence == 4)
    }

    @Test("a live record after a prepend is applied at the end")
    func liveRecordAfterPrependIsApplied() {
        var feed = TranscriptFeed()
        feed.beginLoad()
        feed.finishLoad([record("c")], sequence: 5, keepRecords: true)
        feed.prependOlder([record("a")])
        feed.receive(record("d"), sequence: 6)
        #expect(texts(feed) == ["a", "c", "d"])
    }

    @Test("the anchor is the item that was first before the prepend; ids are new after a refold")
    func prependReturnsAnchorOfPreviousFirstItem() {
        var feed = TranscriptFeed()
        feed.beginLoad()
        feed.finishLoad([record("c")], sequence: 1, keepRecords: true)
        let anchor = feed.prependOlder([record("a"), record("b")])
        // The refold numbers the items again, so the anchor is the id of "c" in the new transcript, not the old id.
        let item = feed.transcript?.items.first { if case .user(_, "c", _, _, _) = $0 { true } else { false } }
        #expect(anchor == item?.id)
    }

    @Test("prepending before a load is ignored")
    func prependBeforeLoadIsIgnored() {
        var feed = TranscriptFeed()
        #expect(feed.prependOlder([record("a")]) == nil)
        #expect(feed.transcript == nil)
    }

    /// Measures the fold cost of prepending a 64 MiB-sized window and writes the result to
    /// `.build/measure/prepend-older.txt` in the repository (gitignored). It asserts nothing about time; the decision
    /// on Task 10 is taken from the file.
    @Test("measure: prepending the records of a 64 MiB log")
    func measurePrependOfALargeWindow() throws {
        // The fold cost depends on the item count: 40_000 turns of text, tool call and result, about the items of 64 MiB.
        var older: [AgentEventRecord] = []
        for turn in 0..<30_000 {
            older.append(record(String(repeating: "x", count: 1_000)))
            older.append(call("t\(turn)"))
            older.append(result("t\(turn)"))
        }
        var tail: [AgentEventRecord] = []
        for turn in 30_000..<40_000 {
            tail.append(record("y"))
            tail.append(call("t\(turn)"))
            tail.append(result("t\(turn)"))
        }
        var feed = TranscriptFeed()
        feed.beginLoad()
        feed.finishLoad(tail, sequence: 1, keepRecords: true)
        let clock = ContinuousClock()
        let elapsed = clock.measure { feed.prependOlder(older) }
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let folder = root.appending(path: ".build/measure", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let line = "MEASURE prependOlder \(older.count + tail.count) records: \(elapsed)\n"
        try line.write(to: folder.appending(path: "prepend-older.txt"), atomically: true, encoding: .utf8)
    }
}
