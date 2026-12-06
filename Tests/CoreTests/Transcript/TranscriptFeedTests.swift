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
}
