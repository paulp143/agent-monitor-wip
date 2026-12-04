import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("AgentEvent coding")
struct AgentEventCodingTests {
    static let samples: [AgentEvent] = [
        .sessionInfo(SessionInfo(sessionId: "s1", tools: ["Bash"])),
        .userMessage(UserMessage(text: "hi")),
        .assistantText(AssistantText(text: "a")),
        .thinking(Thinking(text: "")),
        .toolCall(ToolCall(
            id: "t1", name: "Edit", input: ["file_path": "/p"],
            edits: [FileEdit(path: "/p", replacements: [TextReplacement(oldText: "a", newText: "b")])]
        )),
        .toolResult(ToolResult(toolCallId: "t1", content: "ok", isError: false)),
        .plan(Plan(entries: [PlanEntry(content: "c", status: .pending)])),
        .permissionRequest(PermissionRequest(id: "r1", toolName: "Bash", input: ["command": "ls"])),
        .question(UserQuestion(id: "q1", questions: [Question(text: "Q?")])),
        .requestResolved(RequestResolution(requestId: "r1", outcome: .allowed, decidedBy: .user)),
        .turnEnded(TurnEnd(outcome: .completed)),
        .agentError(AgentError(message: "m")),
        .rateLimit(RateLimitStatus(status: "allowed")),
        .stderr(StderrLine(text: "x")),
        .processStarted(ProcessStart()),
        .stopRequested,
        .processExited(ProcessExit(termination: .exited(code: 0), stopRequested: false, stopStage: nil)),
        .launchFailed(LaunchFailure(message: "m")),
        .unknown(UnknownEvent(agentKind: nil, type: "futureKind", raw: ["kind": "futureKind", "data": ["x": 1]])),
    ]

    private func decode(_ text: String) throws -> AgentEvent {
        try PersistenceCoding.makeDecoder().decode(AgentEvent.self, from: Data(text.utf8))
    }

    private func json(_ event: AgentEvent) throws -> String {
        let data = try PersistenceCoding.makeEncoder().encode(event)
        return try #require(String(data: data, encoding: .utf8))
    }

    @Test("every case survives a round trip", arguments: samples)
    func roundTrip(event: AgentEvent) throws {
        let data = try PersistenceCoding.makeEncoder().encode(event)
        #expect(try PersistenceCoding.makeDecoder().decode(AgentEvent.self, from: data) == event)
    }

    @Test("kind strings are pinned because they are persisted")
    func kindStrings() {
        #expect(Self.samples.map(\.kind) == [
            "sessionInfo", "userMessage", "assistantText", "thinking", "toolCall", "toolResult", "plan",
            "permissionRequest", "question", "requestResolved", "turnEnded", "agentError", "rateLimit",
            "stderr", "processStarted", "stopRequested", "processExited", "launchFailed", "unknown",
        ])
    }

    @Test("the envelope is kind plus data, with sorted keys")
    func envelopeGolden() throws {
        #expect(try json(.turnEnded(TurnEnd(outcome: .completed))) == "{\"data\":{\"outcome\":\"completed\"},\"kind\":\"turnEnded\"}")
    }

    @Test("stopRequested writes an empty data object")
    func stopRequestedData() throws {
        #expect(try json(.stopRequested) == "{\"data\":{},\"kind\":\"stopRequested\"}")
    }

    @Test("an unknown kind decodes to unknown with the whole object as raw")
    func unknownKindKeepsWholeObject() throws {
        let event = try decode("{\"kind\":\"futureKind\",\"data\":{\"x\":1}}")
        #expect(event == .unknown(UnknownEvent(
            agentKind: nil, type: "futureKind", raw: ["kind": "futureKind", "data": ["x": 1]]
        )))
    }

    @Test("a broken payload decodes to unknown and keeps the kind as type")
    func brokenPayloadBecomesUnknown() throws {
        let event = try decode("{\"kind\":\"toolCall\",\"data\":{}}")
        guard case .unknown(let unknown) = event else {
            Issue.record("expected .unknown, got \(event)")
            return
        }
        #expect(unknown.type == "toolCall")
    }

    @Test("an object without kind decodes to unknown with type nil")
    func missingKindBecomesUnknown() throws {
        let event = try decode("{\"data\":{}}")
        guard case .unknown(let unknown) = event else {
            Issue.record("expected .unknown, got \(event)")
            return
        }
        #expect(unknown.type == nil)
    }

    @Test("a value that is not an object throws")
    func nonObjectThrows() {
        #expect(throws: (any Error).self) { try decode("[1]") }
    }
}
