import Foundation
import Testing
@testable import AgentMonitorCore

/// Golden JSON for the interaction and lifecycle payloads. Keys are sorted and nil optionals are omitted.
@Suite("Payload coding: interaction and lifecycle")
struct InteractionLifecycleCodingTests {
    private func json<T: Encodable>(_ value: T) throws -> String {
        let data = try PersistenceCoding.makeEncoder().encode(value)
        return try #require(String(data: data, encoding: .utf8))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        try PersistenceCoding.makeDecoder().decode(type, from: Data(text.utf8))
    }

    @Test("PermissionRequest always writes options and suggestions")
    func permissionRequestGolden() throws {
        let request = PermissionRequest(id: "r1", toolName: "Bash", input: ["command": "ls"])
        #expect(try json(request) == "{\"id\":\"r1\",\"input\":{\"command\":\"ls\"},\"options\":[],\"suggestions\":[],\"toolName\":\"Bash\"}")
    }

    @Test("PermissionOptionKind is stored as a single string and keeps unknown values")
    func permissionOptionKind() throws {
        let option = PermissionOption(id: "allow", label: "Allow", kind: .allowOnce)
        #expect(try json(option) == "{\"id\":\"allow\",\"kind\":\"allowOnce\",\"label\":\"Allow\"}")
        let unknown = try decode(PermissionOptionKind.self, "\"allowForever\"")
        #expect(unknown.rawValue == "allowForever")
    }

    @Test("Question and UserQuestion golden form")
    func questionGolden() throws {
        let question = Question(text: "Q?", options: [QuestionOption(label: "A")])
        #expect(try json(question) == "{\"multiSelect\":false,\"options\":[{\"label\":\"A\"}],\"text\":\"Q?\"}")
        let asked = UserQuestion(id: "q1", questions: [question])
        #expect(try json(asked) == "{\"id\":\"q1\",\"questions\":[{\"multiSelect\":false,\"options\":[{\"label\":\"A\"}],\"text\":\"Q?\"}]}")
    }

    @Test("RequestResolution keeps the answers map")
    func resolutionWithAnswers() throws {
        let resolution = RequestResolution(requestId: "r1", outcome: .answered, decidedBy: .user, answers: ["Q?": "A"])
        let text = "{\"answers\":{\"Q?\":\"A\"},\"decidedBy\":\"user\",\"outcome\":\"answered\",\"requestId\":\"r1\"}"
        #expect(try json(resolution) == text)
        #expect(try decode(RequestResolution.self, text) == resolution)
    }

    @Test("ruleSummary is optional: old records decode without it, and a summary round-trips")
    func ruleSummaryIsOptional() throws {
        let old = "{\"decidedBy\":\"user\",\"outcome\":\"allowed\",\"requestId\":\"r1\"}"
        #expect(try decode(RequestResolution.self, old).ruleSummary == nil)
        let summary = RuleSummary(toolName: "Bash", pattern: "git status", scope: .project)
        let resolution = RequestResolution(requestId: "r1", outcome: .allowed, decidedBy: .autoRule,
                                           ruleId: "rule-1", ruleSummary: summary)
        #expect(try decode(RequestResolution.self, try json(resolution)) == resolution)
        #expect(try json(summary) == "{\"pattern\":\"git status\",\"scope\":\"project\",\"toolName\":\"Bash\"}")
    }

    @Test("outcome and source raw values are pinned")
    func enumRawValues() {
        #expect([ResolutionOutcome.allowed, .denied, .answered, .cancelled].map(\.rawValue)
            == ["allowed", "denied", "answered", "cancelled"])
        #expect([ResolutionSource.user, .autoRule, .app].map(\.rawValue) == ["user", "autoRule", "app"])
        #expect([TurnOutcome.completed, .failed, .interrupted].map(\.rawValue) == ["completed", "failed", "interrupted"])
    }

    @Test("TurnEnd omits nil fields")
    func turnEndGolden() throws {
        let end = TurnEnd(outcome: .failed, subtype: "success", costUSD: 0.25)
        #expect(try json(end) == "{\"costUSD\":0.25,\"outcome\":\"failed\",\"subtype\":\"success\"}")
    }

    @Test("TokenUsage, AgentError and RateLimitStatus golden form")
    func smallPayloadsGolden() throws {
        #expect(try json(TokenUsage(inputTokens: 3)) == "{\"inputTokens\":3}")
        #expect(try json(AgentError(message: "m", code: "model_not_found")) == "{\"code\":\"model_not_found\",\"message\":\"m\"}")
        #expect(try json(RateLimitStatus(status: "allowed")) == "{\"status\":\"allowed\",\"windows\":[]}")
    }

    @Test("StderrLine, ProcessStart and LaunchFailure golden form")
    func processPayloadsGolden() throws {
        #expect(try json(StderrLine(text: "x")) == "{\"isTruncated\":false,\"text\":\"x\"}")
        #expect(try json(ProcessStart()) == "{}")
        #expect(try json(ProcessStart(resumedSessionId: "c1")) == "{\"resumedSessionId\":\"c1\"}")
        #expect(try json(LaunchFailure(message: "m")) == "{\"message\":\"m\"}")
    }

    @Test("UnknownEvent keeps a nested raw object")
    func unknownEventNestedRaw() throws {
        let event = UnknownEvent(agentKind: .claude, type: "system/status", raw: ["x": 1, "nested": ["a": [true, nil]]])
        let text = try json(event)
        #expect(text == "{\"agentKind\":\"claude\",\"raw\":{\"nested\":{\"a\":[true,null]},\"x\":1},\"type\":\"system/status\"}")
        #expect(try decode(UnknownEvent.self, text) == event)
    }

    @Test("skill is optional in userMessage")
    func skillIsOptionalInUserMessage() throws {
        // A record without the key (written before S8) decodes with no skill and encodes as before.
        let old = try decode(UserMessage.self, "{\"isSynthetic\":false,\"text\":\"hallo\"}")
        #expect(old.skill == nil)
        #expect(try json(UserMessage(text: "hallo")) == "{\"isSynthetic\":false,\"text\":\"hallo\"}")
        let withSkill = UserMessage(text: "Prüfe.", isSynthetic: false, skill: SkillUse(name: "review", arguments: "a.swift"))
        #expect(try decode(UserMessage.self, try json(withSkill)) == withSkill)
    }
}
