import Foundation
import Testing
@testable import AgentMonitorCore

@Suite("ClaudeEventMapper")
struct ClaudeEventMapperTests {
    /// Lines of one direction of a recording as `ProcessLine`s, in file order. `err` lines are raw text.
    static func processLines(_ scenario: String, _ direction: String) throws -> [ProcessLine] {
        try ClaudeFixture.load(scenario).filter { $0.dir == direction }.map { record in
            if case .string(let text) = record.line {
                return ProcessLine(bytes: Data(text.utf8))
            }
            return ProcessLine(bytes: try record.line.serialized())
        }
    }

    /// Maps all stdout lines of a recording with one mapper, in order.
    static func stdoutEvents(_ scenario: String) throws -> [AgentEvent] {
        var mapper = ClaudeEventMapper()
        return try processLines(scenario, "out").flatMap { mapper.map(stdout: $0) }
    }

    @Test("init maps to sessionInfo with tools and version")
    func initMapsToSessionInfo() throws {
        // The todo recording is used because only its init event lists tools (text has none).
        let initLine = try #require(try ClaudeFixture.outLines("todo").first {
            $0["type"]?.stringValue == "system" && $0["subtype"]?.stringValue == "init"
        })
        let events = try Self.stdoutEvents("todo")
        let info = try #require(events.compactMap { event -> SessionInfo? in
            if case .sessionInfo(let info) = event { return info }
            return nil
        }.first)
        #expect(info.tools == initLine["tools"]?.arrayValue?.compactMap(\.stringValue))
        #expect(!info.tools.isEmpty)
        #expect(info.cliVersion == initLine["claude_code_version"]?.stringValue)
        #expect(info.cliVersion == "2.1.318")
        #expect(info.model == initLine["model"]?.stringValue)
        #expect(info.permissionMode == initLine["permissionMode"]?.stringValue)
    }

    @Test("a thinking block maps to empty thinking")
    func thinkingBlockMapsToEmptyThinking() throws {
        let thinking = try Self.stdoutEvents("thinking").compactMap { event -> Thinking? in
            if case .thinking(let value) = event { return value }
            return nil
        }
        #expect(!thinking.isEmpty)
        #expect(thinking.allSatisfy { $0.text.isEmpty })
    }

    @Test("a truncated line yields agentError and unknown with the first 65536 bytes, without parsing")
    func truncatedLineIsNotParsed() {
        // Valid JSON for an init event, but truncated: it must not become sessionInfo.
        var mapper = ClaudeEventMapper()
        let padding = String(repeating: "a", count: 70_000)
        let line = ProcessLine(bytes: Data("{\"type\":\"system\",\"subtype\":\"init\",\"pad\":\"\(padding)".utf8), isTruncated: true)
        let events = mapper.map(stdout: line)
        #expect(events.count == 2)
        guard events.count == 2 else { return }
        if case .agentError(let error) = events[0] {
            #expect(error.code == "claude.truncatedLine")
        } else {
            Issue.record("first event is not agentError")
        }
        let expectedRaw = String(decoding: line.bytes.prefix(65_536), as: UTF8.self)
        #expect(events[1] == .unknown(UnknownEvent(agentKind: .claude, type: nil, raw: .string(expectedRaw))))
    }

    @Test("non-JSON stdout yields unknown with the text")
    func nonJSONStdoutIsUnknown() {
        var mapper = ClaudeEventMapper()
        let events = mapper.map(stdout: ProcessLine(bytes: Data("plain text, not JSON".utf8)))
        #expect(events == [.unknown(UnknownEvent(agentKind: .claude, type: nil, raw: .string("plain text, not JSON")))])
    }

    @Test("every unknown carries agentKind claude, and stderr is never unknown")
    func everyUnknownCarriesClaudeKind() throws {
        for scenario in ClaudeFixture.scenarioNames {
            var mapper = ClaudeEventMapper()
            var events: [AgentEvent] = []
            for line in try Self.processLines(scenario, "out") {
                events += mapper.map(stdout: line)
            }
            for line in try Self.processLines(scenario, "err") {
                events.append(mapper.map(stderr: line))
            }
            for event in events {
                if case .unknown(let unknown) = event {
                    #expect(unknown.agentKind == .claude, "\(scenario): unknown without agentKind claude")
                }
            }
        }
    }

    @Test("permission_allow control_request maps to permissionRequest with the tool_use id and is pending")
    func permissionRequestIsPending() throws {
        let request = try #require(try ClaudeFixture.outLines("permission_allow").first {
            $0["type"]?.stringValue == "control_request"
        })
        let body = try #require(request["request"])
        let requestId = try #require(request["request_id"]?.stringValue)
        // Feed the lines up to the control_request only: the tool_result that follows would clear the entry.
        var mapper = ClaudeEventMapper()
        var events: [AgentEvent] = []
        for line in try Self.processLines("permission_allow", "out") {
            events += mapper.map(stdout: line)
            if events.contains(where: { $0.kind == "permissionRequest" }) { break }
        }
        let permission = try #require(events.compactMap { event -> PermissionRequest? in
            if case .permissionRequest(let value) = event { return value }
            return nil
        }.first)
        #expect(permission.id == requestId)
        #expect(permission.toolName == body["tool_name"]?.stringValue)
        #expect(permission.toolCallId == body["tool_use_id"]?.stringValue)
        #expect(permission.input == body["input"])
        #expect(permission.description == body["description"]?.stringValue)
        #expect(permission.suggestions == body["permission_suggestions"]?.arrayValue)
        let pending = try #require(mapper.pendingRequests[requestId])
        #expect(pending.kind == .permission)
        #expect(pending.toolCallId == permission.toolCallId)
        #expect(pending.input == body["input"])
    }

    @Test("a repeated request id gives no second pending entry, but the event is still emitted")
    func repeatedRequestIdKeepsOnePendingEntry() throws {
        let request = try #require(try ClaudeFixture.outLines("permission_allow").first {
            $0["type"]?.stringValue == "control_request"
        })
        let line = ProcessLine(bytes: try request.serialized())
        var mapper = ClaudeEventMapper()
        let first = mapper.map(stdout: line)
        let second = mapper.map(stdout: line)
        #expect(first.count == 1)
        #expect(second.count == 1)
        #expect(mapper.pendingRequests.count == 1)
    }

    @Test("AskUserQuestion maps to question with options")
    func askUserMapsToQuestion() throws {
        let events = try Self.stdoutEvents("ask_user")
        let question = try #require(events.compactMap { event -> UserQuestion? in
            if case .question(let value) = event { return value }
            return nil
        }.first)
        let request = try #require(try ClaudeFixture.outLines("ask_user").first {
            $0["request"]?["tool_name"]?.stringValue == "AskUserQuestion"
        })
        #expect(question.id == request["request_id"]?.stringValue)
        #expect(question.toolCallId == request["request"]?["tool_use_id"]?.stringValue)
        let first = try #require(question.questions.first)
        #expect(first.text == request["request"]?["input"]?["questions"]?[0]?["question"]?.stringValue)
        #expect(first.multiSelect == false)
        #expect(first.options.map(\.label) == ["Red", "Blue"])
    }

    @Test("a tool_result for the pending tool call clears it")
    func toolResultClearsPendingRequest() throws {
        var mapper = ClaudeEventMapper()
        for line in try Self.processLines("permission_allow", "out") {
            _ = mapper.map(stdout: line)
        }
        #expect(mapper.pendingRequests.isEmpty)
    }

    @Test("drainPending returns the pending requests and empties the mapper")
    func drainPendingEmptiesTheMapper() throws {
        var mapper = ClaudeEventMapper()
        // Up to and including the control_request, before its tool_result.
        for line in try Self.processLines("permission_allow", "out") {
            _ = mapper.map(stdout: line)
            if mapper.pendingRequests.isEmpty == false { break }
        }
        let drained = mapper.drainPending()
        #expect(drained.count == 1)
        #expect(drained.first?.kind == .permission)
        #expect(mapper.pendingRequests.isEmpty)
        #expect(mapper.drainPending().isEmpty)
    }
}
