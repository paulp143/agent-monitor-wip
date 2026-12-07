import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ControlResponse", .timeLimit(.minutes(1)))
struct ControlResponseTests {
    private let epoch = Date(timeIntervalSince1970: 0)

    private func record(_ event: AgentEvent) -> AgentEventRecord {
        AgentEventRecord(timestamp: epoch, event: event)
    }

    private func parse(_ line: Data) throws -> JSONValue {
        try JSONValue(parsing: line)
    }

    @Test("a response is one line with sorted keys")
    func oneLineSortedKeys() throws {
        let line = ControlCoding.encodeResponse(.failure(ControlError(.unknownSession, "No session with this id.")))
        #expect(line.last == 0x0A)
        #expect(line.dropLast().contains(0x0A) == false)
        #expect(String(decoding: line, as: UTF8.self).hasPrefix("{\"error\":{"))
    }

    @Test("a failure envelope carries code and message")
    func failureEnvelope() throws {
        let line = ControlCoding.encodeResponse(.failure(ControlError(.unknownSession, "No session with this id.")))
        let value = try parse(line)
        #expect(value["ok"]?.boolValue == false)
        #expect(value["v"] == .integer(1))
        #expect(value["error"]?["code"]?.stringValue == "unknownSession")
        #expect(value["error"]?["message"]?.stringValue == "No session with this id.")
    }

    @Test("errorCode reads ok and failure envelopes")
    func errorCodeReads() throws {
        let ok = ControlCoding.encodeResponse(.ok(.sent(session: SessionID(), resumed: false)))
        #expect(try ControlCoding.errorCode(inResponse: ok) == nil)

        let failure = ControlCoding.encodeResponse(.failure(ControlError(.sessionBusy, "busy")))
        #expect(try ControlCoding.errorCode(inResponse: failure) == .sessionBusy)
    }

    @Test("errorCode gives protocolError for something that is not an envelope")
    func errorCodeRejectsGarbage() {
        do {
            _ = try ControlCoding.errorCode(inResponse: Data("not json\n".utf8))
            Issue.record("garbage was accepted")
        } catch {
            #expect(error.code == .protocolError)
        }
    }

    @Test("an oversized records response drops the oldest records")
    func oversizedRecordsDropOldest() throws {
        let big = String(repeating: "x", count: 100_000)
        let records = (0..<200).map { index in
            record(.userMessage(UserMessage(text: "\(index):\(big)")))
        }
        let line = ControlCoding.encodeResponse(.ok(.records(
            session: SessionID(), records: records, truncatedHead: false, skippedLines: 0)))

        #expect(line.count <= ControlProtocol.maxResponseBytes)
        let value = try parse(line)
        #expect(value["result"]?["truncatedHead"]?.boolValue == true)
        let kept = value["result"]?["records"]
        guard case .array(let items) = kept ?? .null else {
            Issue.record("records is not an array")
            return
        }
        #expect(items.count < records.count)
        #expect(items.count > 0)
        // The newest record survives: the last kept text ends with the last index.
        let lastText = items.last?["event"]?["data"]?["text"]?.stringValue ?? ""
        #expect(lastText.hasPrefix("199:"))
    }

    @Test("the default filter keeps conversation kinds and the tail")
    func defaultFilter() {
        let records = [
            record(.userMessage(UserMessage(text: "a"))),
            record(.thinking(Thinking(text: "hmm"))),
            record(.stderr(StderrLine(text: "warn"))),
            record(.assistantText(AssistantText(text: "answer"))),
            record(.turnEnded(TurnEnd(outcome: .completed))),
        ]
        let filtered = ControlRecordFilter.apply(records, tail: 10, includeAll: false)
        #expect(filtered.map { $0.event.kind } == ["userMessage", "assistantText", "turnEnded"])
        // The last answer stays even when it is outside the tail.
        #expect(ControlRecordFilter.apply(records, tail: 1, includeAll: false).map { $0.event.kind }
            == ["assistantText", "turnEnded"])
    }

    @Test("assistant text is always kept by the default filter, even with tail 1")
    func assistantTextKept() {
        let records = [
            record(.assistantText(AssistantText(text: "the answer"))),
            record(.thinking(Thinking(text: "after"))),
        ]
        let kinds = ControlRecordFilter.apply(records, tail: 1, includeAll: false).map { $0.event.kind }
        #expect(kinds == ["assistantText"])
    }

    @Test("thinking steps are kept only with --all")
    func thinkingWithAll() {
        let records = [record(.thinking(Thinking(text: "hmm"))), record(.stderr(StderrLine(text: "warn")))]
        #expect(ControlRecordFilter.apply(records, tail: 10, includeAll: false).isEmpty)
        #expect(ControlRecordFilter.apply(records, tail: 10, includeAll: true).map { $0.event.kind } == ["thinking", "stderr"])
    }

    @Test("all keeps every kind")
    func allKinds() {
        let records = [record(.stderr(StderrLine(text: "x"))), record(.userMessage(UserMessage(text: "y")))]
        #expect(ControlRecordFilter.apply(records, tail: 10, includeAll: true).count == 2)
    }

    @Test("a summary carries the count of pending requests, not their content")
    func summaryHasOnlyCount() throws {
        let project = Project(directory: URL(fileURLWithPath: "/private/tmp/amw-p6-summary"))
        let metadata = SessionMetadata(name: "S", project: project, agentKind: .claude, createdAt: epoch)
        let snapshot = SessionSnapshot(metadata: metadata, status: .idle, pendingRequests: [],
                                       usedFallbackShell: false, hasLiveProcess: true)
        let summary = ControlSessionSummary(snapshot: snapshot)
        #expect(summary.pendingRequests == 0)
        #expect(summary.hasLiveProcess)
        #expect(summary.canSend)
        #expect(summary.control == nil)
        #expect(summary.projectName == project.displayName)
    }
}
