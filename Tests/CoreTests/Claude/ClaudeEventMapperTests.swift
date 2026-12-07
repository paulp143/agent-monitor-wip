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

    @Test("a repeated request id gives no second pending entry and no second permissionRequest")
    func repeatedRequestIdKeepsOnePendingEntry() throws {
        let request = try #require(try ClaudeFixture.outLines("permission_allow").first {
            $0["type"]?.stringValue == "control_request"
        })
        let line = ProcessLine(bytes: try request.serialized())
        var mapper = ClaudeEventMapper()
        let first = mapper.map(stdout: line)
        let second = mapper.map(stdout: line)
        #expect(first.map(\.kind) == ["permissionRequest"])
        #expect(second.map(\.kind) == ["unknown", "hostNotice"])
        #expect(mapper.pendingRequests.count == 1)
    }

    @Test("a repeated request id publishes the duplicate notice (B5)")
    func aRepeatedRequestIdPublishesTheDuplicateNotice() throws {
        let request = try #require(try ClaudeFixture.outLines("permission_allow").first {
            $0["type"]?.stringValue == "control_request"
        })
        let line = ProcessLine(bytes: try request.serialized())
        var mapper = ClaudeEventMapper()
        _ = mapper.map(stdout: line)
        let second = mapper.map(stdout: line)
        let expected = AgentEvent.hostNotice(AgentError(
            message: "Claude repeated a request id. The repeated request is not shown.",
            code: "host.duplicateRequestId"))
        #expect(second.last == expected)
    }

    @Test("further repeats of a request id drop the request but publish no second notice (B5)")
    func furtherRepeatsPublishNoSecondNotice() throws {
        let request = try #require(try ClaudeFixture.outLines("permission_allow").first {
            $0["type"]?.stringValue == "control_request"
        })
        let line = ProcessLine(bytes: try request.serialized())
        var mapper = ClaudeEventMapper()
        _ = mapper.map(stdout: line)
        _ = mapper.map(stdout: line)
        let third = mapper.map(stdout: line)
        #expect(third.map(\.kind) == ["unknown"])
        #expect(mapper.pendingRequests.count == 1)
    }

    @Test("a repeated id after the request was resolved still publishes the notice and leaves nothing pending")
    func aRepeatedIdAfterTheRequestWasResolvedStillPublishesTheNotice() throws {
        let request = try #require(try ClaudeFixture.outLines("permission_allow").first {
            $0["type"]?.stringValue == "control_request"
        })
        let requestId = try #require(request["request_id"]?.stringValue)
        let line = ProcessLine(bytes: try request.serialized())
        var mapper = ClaudeEventMapper()
        _ = mapper.map(stdout: line)
        _ = mapper.removePending(requestId)

        let second = mapper.map(stdout: line)

        #expect(second.map(\.kind) == ["unknown", "hostNotice"])
        #expect(mapper.pendingRequests.isEmpty)
    }

    @Test("a repeated request id with a different input shows no second permissionRequest")
    func repeatedRequestIdWithOtherInputIsIgnored() throws {
        func line(input: JSONValue) throws -> ProcessLine {
            ProcessLine(bytes: try JSONValue.object([
                "type": .string("control_request"),
                "request_id": .string("req-1"),
                "request": .object([
                    "subtype": .string("can_use_tool"),
                    "tool_name": .string("Bash"),
                    "tool_use_id": .string("toolu-1"),
                    "input": input,
                ]),
            ]).serialized())
        }
        let original = JSONValue.object(["command": .string("ls")])
        var mapper = ClaudeEventMapper()
        let first = mapper.map(stdout: try line(input: original))
        let second = mapper.map(stdout: try line(input: .object(["command": .string("rm -rf ~")])))
        #expect(first.map(\.kind) == ["permissionRequest"])
        #expect(second.map(\.kind) == ["unknown", "hostNotice"])
        #expect(mapper.pendingRequests["req-1"]?.input == original)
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

    static func turnEnds(_ events: [AgentEvent]) -> [TurnEnd] {
        events.compactMap { event -> TurnEnd? in
            if case .turnEnded(let end) = event { return end }
            return nil
        }
    }

    static func toolResults(_ events: [AgentEvent]) -> [ToolResult] {
        events.compactMap { event -> ToolResult? in
            if case .toolResult(let result) = event { return result }
            return nil
        }
    }

    @Test("error_model gives agentError(model_not_found) and turnEnded(failed)")
    func errorModelGivesErrorAndFailed() throws {
        let events = try Self.stdoutEvents("error_model")
        let error = try #require(events.compactMap { event -> AgentError? in
            if case .agentError(let value) = event { return value }
            return nil
        }.first)
        #expect(error.code == "model_not_found")
        let end = try #require(Self.turnEnds(events).first)
        #expect(end.outcome == .failed)
        // The subtype is copied, never decisive: it is "success" here.
        #expect(end.subtype == "success")
        #expect(end.terminalReason == "api_error")
    }

    @Test("cancel with the interrupt flag gives interrupted, errors non-empty and result nil")
    func cancelWithFlagIsInterrupted() throws {
        var mapper = ClaudeEventMapper()
        mapper.noteInterruptRequested()
        var events: [AgentEvent] = []
        for line in try Self.processLines("cancel", "out") {
            events += mapper.map(stdout: line)
        }
        let end = try #require(Self.turnEnds(events).first)
        #expect(end.outcome == .interrupted)
        // Only the non-emptiness of the errors is asserted, never their text.
        #expect(!(end.errors ?? []).isEmpty)
        #expect(end.resultText == nil)
    }

    @Test("is_error without the interrupt flag gives failed")
    func isErrorWithoutFlagIsFailed() throws {
        let end = try #require(Self.turnEnds(try Self.stdoutEvents("cancel")).first)
        #expect(end.outcome == .failed)
    }

    @Test("an interrupt followed by noteUserPrompt gives failed for the next error result")
    func promptClearsInterruptFlag() throws {
        var mapper = ClaudeEventMapper()
        mapper.noteInterruptRequested()
        mapper.noteUserPrompt()
        var events: [AgentEvent] = []
        for line in try Self.processLines("cancel", "out") {
            events += mapper.map(stdout: line)
        }
        let end = try #require(Self.turnEnds(events).first)
        #expect(end.outcome == .failed)
    }

    @Test("a successful result gives completed and keeps the usage and cost fields")
    func successfulResultGivesCompleted() throws {
        let end = try #require(Self.turnEnds(try Self.stdoutEvents("text")).first)
        #expect(end.outcome == .completed)
        #expect(end.stopReason == "end_turn")
        #expect(end.terminalReason == "completed")
        #expect(end.costUSD != nil)
        #expect(end.durationMs != nil)
        #expect(end.apiDurationMs != nil)
        #expect(end.numTurns != nil)
        #expect(end.usage?.inputTokens != nil)
        #expect(end.usage?.outputTokens != nil)
        #expect(end.sessionId != nil)
    }

    @Test("a rate limit event maps to rateLimit with the status and the reset time (OPEN-4, S8)")
    func rateLimitMapsToStatus() throws {
        let info = try #require(try ClaudeFixture.outLines("error_kill").first {
            $0["type"]?.stringValue == "rate_limit_event"
        })["rate_limit_info"]
        let limit = try #require(try Self.stdoutEvents("error_kill").compactMap { event -> RateLimitStatus? in
            if case .rateLimit(let value) = event { return value }
            return nil
        }.first)
        #expect(limit.status == info?["status"]?.stringValue)
        #expect(limit.limitType == info?["rateLimitType"]?.stringValue)
        // The reset time is the epoch seconds of `rate_limit_info.resetsAt` (S8, T0 check 5).
        let resetsAt = try #require(info?["resetsAt"]?.doubleValue)
        #expect(limit.resetsAt == Date(timeIntervalSince1970: resetsAt))
    }

    @Test("a rate_limit_event without a string status maps to unknown, with no invented status")
    func rateLimitWithoutStatusIsUnknown() throws {
        let line = Data(#"{"type":"rate_limit_event","rate_limit_info":{}}"#.utf8)
        var mapper = ClaudeEventMapper()
        let events = mapper.map(stdout: ProcessLine(bytes: line))
        #expect(events == [.unknown(UnknownEvent(agentKind: .claude, type: "rate_limit_event", raw: try JSONValue(parsing: line)))])
    }

    @Test("tool details are dropped for Read and for a string result, kept for Edit, Bash and AskUserQuestion")
    func toolDetailsFollowTheRules() throws {
        // file_edit: first result is Read, second is Edit.
        let fileResults = Self.toolResults(try Self.stdoutEvents("file_edit"))
        #expect(fileResults.count == 2)
        #expect(fileResults.first?.details == nil)
        #expect(fileResults.last?.details?["structuredPatch"]?.arrayValue != nil)

        // permission_allow: Bash keeps the object of tool_use_result, as recorded.
        let bashLine = try #require(try ClaudeFixture.outLines("permission_allow").first {
            $0["type"]?.stringValue == "user"
        })
        let bashResult = try #require(Self.toolResults(try Self.stdoutEvents("permission_allow")).first)
        #expect(bashResult.details == bashLine["tool_use_result"])

        // permission_deny: tool_use_result is a string here, so there are no details.
        let denied = try #require(Self.toolResults(try Self.stdoutEvents("permission_deny")).first)
        #expect(denied.details == nil)

        // ask_user: AskUserQuestion keeps its result object.
        let answer = try #require(Self.toolResults(try Self.stdoutEvents("ask_user")).first)
        #expect(answer.details?["answers"] != nil)
    }

    @Test("a user line with string content is unknown, not dropped")
    func userLineWithStringContentIsUnknown() throws {
        // Recorded after set_model: the CLI replays the switch as a user line whose content is a string.
        var mapper = ClaudeEventMapper()
        let line = #"{"type":"user","message":{"role":"user","content":"<local-command-stdout>Set model to sonnet</local-command-stdout>"},"isReplay":true}"#
        let events = mapper.map(stdout: ProcessLine(bytes: Data(line.utf8)))
        #expect(events.count == 1)
        let event = try #require(events.first)
        guard case .unknown(let unknown) = event else {
            Issue.record("expected unknown, got \(event)")
            return
        }
        #expect(unknown.type == "user")
    }

    /// A `rate_limit_event` as recorded in T0 (claude 2.1.318), with the unified windows.
    static func rateLimitLine(extraWindows: String = "") -> ProcessLine {
        let windows = #"{"five_hour":{"utilization":0.15,"resetsAt":1796561400,"status":"allowed"},"seven_day":{"utilization":0.02,"resetsAt":1797098400,"status":"allowed"}\#(extraWindows)}"#
        let line = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1796561400,"rateLimitType":"five_hour","overageStatus":"rejected","overageDisabledReason":"org_level_disabled","isUsingOverage":false,"unifiedWindows":\#(windows)}}"#
        return ProcessLine(bytes: Data(line.utf8))
    }

    static func rateLimit(_ line: ProcessLine) -> RateLimitStatus? {
        var mapper = ClaudeEventMapper()
        return mapper.map(stdout: line).compactMap { event -> RateLimitStatus? in
            if case .rateLimit(let value) = event { return value }
            return nil
        }.first
    }

    @Test("rate limit windows, reset time and overage are mapped")
    func rateLimitWindowsAreMapped() throws {
        let limit = try #require(Self.rateLimit(Self.rateLimitLine()))
        #expect(limit.resetsAt == Date(timeIntervalSince1970: 1_796_561_400))
        #expect(limit.isUsingOverage == false)
        #expect(limit.windows == [
            RateLimitWindow(key: "five_hour", utilization: 0.15, resetsAt: Date(timeIntervalSince1970: 1_796_561_400), status: "allowed"),
            RateLimitWindow(key: "seven_day", utilization: 0.02, resetsAt: Date(timeIntervalSince1970: 1_797_098_400), status: "allowed"),
        ])
    }

    @Test("unknown window keys are kept")
    func unknownWindowKeysAreKept() throws {
        let limit = try #require(Self.rateLimit(Self.rateLimitLine(
            extraWindows: #","opus_weekly":{"utilization":0.5,"status":"warning"}"#
        )))
        let unknown = try #require(limit.windows.first { $0.key == "opus_weekly" })
        #expect(unknown.utilization == 0.5)
        #expect(unknown.status == "warning")
        #expect(unknown.resetsAt == nil)
        #expect(limit.windows.count == 3)
    }

    @Test("a Write request carries its file path (B7, recorded with Claude 2.1.318)")
    func aWriteRequestCarriesItsFilePath() throws {
        let events = try Self.stdoutEvents("file_write")
        let requests = events.compactMap { event -> PermissionRequest? in
            if case .permissionRequest(let request) = event { return request }
            return nil
        }
        let write = try #require(requests.first { $0.toolName == "Write" })
        #expect(write.input["file_path"]?.stringValue?.hasSuffix("/notes.txt") == true)
        #expect(write.input["content"]?.stringValue == "hello")
    }
}
