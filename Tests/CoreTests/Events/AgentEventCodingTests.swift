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
        .hostNotice(AgentError(message: "m", code: "host.logWriteFailed")),
        .unknown(UnknownEvent(agentKind: nil, type: "futureKind", raw: ["kind": "futureKind", "data": ["x": 1]])),
    ]

    /// One sample per case with every optional field set (or both nil and set, where the field is a choice).
    static let fullSamples: [AgentEvent] = [
        .sessionInfo(SessionInfo(
            sessionId: "s1", model: "m", workingDirectory: "/w", tools: ["Bash", "Edit"],
            permissionMode: "default", cliVersion: "2.1.0"
        )),
        .userMessage(UserMessage(text: "hi", isSynthetic: true)),
        .assistantText(AssistantText(text: "a", messageId: "msg1", parentToolCallId: "p1")),
        .thinking(Thinking(text: "t", messageId: "msg1", parentToolCallId: "p1")),
        .toolCall(ToolCall(
            id: "t1", name: "Edit", input: ["file_path": "/p", "n": 2],
            edits: [FileEdit(path: "/p", replacements: [
                TextReplacement(oldText: "a", newText: "b"),
                TextReplacement(oldText: nil, newText: "c"),
            ])],
            parentToolCallId: "p1"
        )),
        .toolResult(ToolResult(
            toolCallId: "t1",
            content: .array([.object(["type": .string("text"), "text": .string("ok")])]),
            isError: true,
            details: .object(["stdout": .string("o"), "interrupted": .bool(true)]),
            parentToolCallId: "p1"
        )),
        .plan(Plan(entries: [PlanEntry(content: "c", status: .inProgress, priority: "high")])),
        .permissionRequest(PermissionRequest(
            id: "r1", toolName: "Bash", toolCallId: "t1", input: ["command": "ls"], description: "List files",
            suggestions: [.object(["type": .string("addRules")])],
            options: [PermissionOption(id: "o1", label: "Allow", kind: .allowOnce)]
        )),
        .question(UserQuestion(
            id: "q1", toolCallId: "tq1",
            questions: [Question(text: "Which?", header: "Pick", multiSelect: true,
                                 options: [QuestionOption(label: "A", description: "first")])]
        )),
        .requestResolved(RequestResolution(
            requestId: "r1", outcome: .answered, decidedBy: .autoRule,
            message: "m", answers: ["Which?": "A"], ruleId: "rule1"
        )),
        .turnEnded(TurnEnd(
            outcome: .failed, subtype: "error_max_turns", stopReason: "end_turn", terminalReason: "limit",
            resultText: "done", errors: ["e1"], costUSD: 0.0125, durationMs: 1500, apiDurationMs: 1200,
            numTurns: 3, usage: TokenUsage(inputTokens: 10, outputTokens: 20, cacheReadInputTokens: 30,
                                           cacheCreationInputTokens: 40, thinkingTokens: 50),
            sessionId: "s1"
        )),
        .agentError(AgentError(message: "m", code: "model_not_found")),
        .rateLimit(RateLimitStatus(status: "rejected", limitType: "five_hour",
                                   resetsAt: Date(timeIntervalSince1970: 1_780_000_000.125))),
        .stderr(StderrLine(text: "x", isTruncated: true)),
        .processStarted(ProcessStart(resumedSessionId: "s0")),
        .processExited(ProcessExit(termination: .signaled(signal: 15), stopRequested: true, stopStage: .terminate)),
        .launchFailed(LaunchFailure(message: "m")),
        .hostNotice(AgentError(message: "m", code: "host.logWriteFailed")),
        .unknown(UnknownEvent(agentKind: .agy, type: "x/y", raw: ["type": "x/y", "data": ["x": 1]])),
    ]

    private func decode(_ text: String) throws -> AgentEvent {
        try PersistenceCoding.makeDecoder().decode(AgentEvent.self, from: Data(text.utf8))
    }

    private func json(_ event: AgentEvent) throws -> String {
        let data = try PersistenceCoding.makeEncoder().encode(event)
        return try #require(String(data: data, encoding: .utf8))
    }

    @Test("every case survives a round trip", arguments: samples + fullSamples)
    func roundTrip(event: AgentEvent) throws {
        let data = try PersistenceCoding.makeEncoder().encode(event)
        #expect(try PersistenceCoding.makeDecoder().decode(AgentEvent.self, from: data) == event)
    }

    @Test("the full samples cover the same kinds as the minimal samples")
    func fullSamplesCoverEveryKind() {
        #expect(Self.fullSamples.map(\.kind) == Self.samples.map(\.kind).filter { $0 != "stopRequested" })
    }

    @Test("kind strings are pinned because they are persisted")
    func kindStrings() {
        #expect(Self.samples.map(\.kind) == [
            "sessionInfo", "userMessage", "assistantText", "thinking", "toolCall", "toolResult", "plan",
            "permissionRequest", "question", "requestResolved", "turnEnded", "agentError", "rateLimit",
            "stderr", "processStarted", "stopRequested", "processExited", "launchFailed", "hostNotice", "unknown",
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

    @Test("modelChanged round-trips with its kind")
    func modelChangedRoundTrip() throws {
        let event = AgentEvent.modelChanged(ModelChange(from: "haiku", to: "sonnet"))
        #expect(event.kind == "modelChanged")
        let data = try PersistenceCoding.makeEncoder().encode(event)
        #expect(try PersistenceCoding.makeDecoder().decode(AgentEvent.self, from: data) == event)
    }
}
