import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("AgentEventRecord and JSONL lines")
struct AgentEventRecordTests {
    // 2026-12-04T10:15:30.250Z
    private let stamp = Date(timeIntervalSince1970: 1_796_379_330.25)

    @Test("a line never contains a newline byte, even when the text has one")
    func noNewlineByte() throws {
        let event = AgentEvent.assistantText(AssistantText(text: "first\nsecond\u{2028}third"))
        let line = try EventLogCoding.encodeLine(AgentEventRecord(timestamp: stamp, event: event))
        #expect(!line.contains(0x0A))
        #expect(try EventLogCoding.decodeLine(line).event == event)
    }

    @Test("golden line: keys v, ts and event in sorted order")
    func goldenLine() throws {
        let line = try EventLogCoding.encodeLine(AgentEventRecord(timestamp: stamp, event: .stopRequested))
        let text = try #require(String(data: line, encoding: .utf8))
        #expect(text == "{\"event\":{\"data\":{},\"kind\":\"stopRequested\"},\"ts\":\"2026-12-04T10:15:30.250Z\",\"v\":1}")
    }

    @Test("a record round trips with the timestamp within one millisecond")
    func roundTrip() throws {
        let original = AgentEventRecord(timestamp: stamp, event: .launchFailed(LaunchFailure(message: "m")))
        let decoded = try EventLogCoding.decodeLine(try EventLogCoding.encodeLine(original))
        #expect(decoded.event == original.event)
        #expect(decoded.version == AgentEventRecord.currentVersion)
        #expect(abs(decoded.timestamp.timeIntervalSince(stamp)) < 0.001)
    }

    @Test("lines without v, ts or event throw")
    func missingFieldsThrow() {
        #expect(throws: (any Error).self) {
            try EventLogCoding.decodeLine(Data("{\"ts\":\"2026-12-04T10:15:30.250Z\",\"event\":{\"kind\":\"stopRequested\",\"data\":{}}}".utf8))
        }
        #expect(throws: (any Error).self) {
            try EventLogCoding.decodeLine(Data("{\"v\":1,\"event\":{\"kind\":\"stopRequested\",\"data\":{}}}".utf8))
        }
        #expect(throws: (any Error).self) {
            try EventLogCoding.decodeLine(Data("{\"v\":1,\"ts\":\"2026-12-04T10:15:30.250Z\"}".utf8))
        }
    }

    @Test("a newer version is decoded best effort and unknown kinds become unknown")
    func newerVersion() throws {
        let line = Data("{\"event\":{\"kind\":\"futureKind\",\"data\":{\"x\":1}},\"ts\":\"2026-12-04T10:15:30.250Z\",\"v\":2}".utf8)
        let record = try EventLogCoding.decodeLine(line)
        #expect(record.version == 2)
        guard case .unknown(let unknown) = record.event else {
            Issue.record("expected .unknown, got \(record.event)")
            return
        }
        #expect(unknown.type == "futureKind")
    }
}
