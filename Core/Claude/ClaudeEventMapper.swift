import Foundation

/// Maps the lines of Claude Code's stream-json output to `AgentEvent`s.
///
/// Pure: no process and no I/O, so it is testable with recorded lines. Each stdout line is parsed once. Anything
/// that is not mapped becomes `.unknown` with the complete raw object (nothing is dropped). Mapping table:
/// `docs/spec/claude-adapter.md`.
public struct ClaudeEventMapper: Sendable {
    /// Bytes of a truncated line that are kept as the raw value of its `unknown` event. The line is never parsed.
    static let truncatedRawLimit = 65_536

    /// Tool name by tool call id, learned from `tool_use` blocks. Used to choose `ToolResult.details`.
    private var toolNames: [String: String] = [:]

    /// Requests that Claude waits on, by request id. Added by `control_request`, removed by a `tool_result` of the
    /// same tool call or by the caller (`removePending`, `drainPending`).
    public private(set) var pendingRequests: [String: ClaudePendingRequest] = [:]

    /// Every `can_use_tool` request id seen in this session. A repeated id is reported as `unknown` and a host notice, so
    /// the session does not wait silently for an answer (B5).
    private var seenRequestIds: Set<String> = []
    /// True once the duplicate-id host notice was emitted for this session.
    private var duplicateNoticeShown = false

    /// Set by `noteInterruptRequested()`; a `result` with `is_error` then means the user cancelled the turn.
    private var interruptRequested = false

    public init() {}

    /// Called when the app sends an interrupt (or stops the process). The next error `result` is then `interrupted`.
    public mutating func noteInterruptRequested() {
        interruptRequested = true
    }

    /// Called when the interrupt line could not be written. No `result` follows an interrupt Claude never read,
    /// so the flag is cleared and a later real error stays `failed`.
    public mutating func noteInterruptAborted() {
        interruptRequested = false
    }

    /// Called when the app sends a prompt. An interrupt flag from an idle interrupt no longer applies.
    public mutating func noteUserPrompt() {
        interruptRequested = false
    }

    /// Removes and returns the pending request with this id, if there is one.
    public mutating func removePending(_ id: String) -> ClaudePendingRequest? {
        pendingRequests.removeValue(forKey: id)
    }

    /// Removes and returns all pending requests, sorted by request id.
    public mutating func drainPending() -> [ClaudePendingRequest] {
        let drained = pendingRequests.values.sorted { $0.id < $1.id }
        pendingRequests = [:]
        return drained
    }

    /// Maps one stdout line. Returns the events in order; a line can give several.
    public mutating func map(stdout line: ProcessLine) -> [AgentEvent] {
        guard !line.isTruncated else {
            let raw = String(decoding: line.bytes.prefix(Self.truncatedRawLimit), as: UTF8.self)
            return [
                .agentError(AgentError(message: "Claude output line exceeded the line limit and was not parsed", code: "claude.truncatedLine")),
                .unknown(UnknownEvent(agentKind: .claude, type: nil, raw: .string(raw))),
            ]
        }
        let value: JSONValue
        do {
            value = try JSONValue(parsing: line.bytes)
        } catch {
            return [.unknown(UnknownEvent(agentKind: .claude, type: nil, raw: .string(line.text)))]
        }
        guard value.objectValue != nil else {
            return [.unknown(UnknownEvent(agentKind: .claude, type: nil, raw: .string(line.text)))]
        }
        switch value["type"]?.stringValue {
        case "system":
            return mapSystem(value)
        case "assistant":
            return mapAssistant(value)
        case "user":
            return mapUser(value)
        case "control_request":
            return mapControlRequest(value)
        case "result":
            return mapResult(value)
        case "rate_limit_event":
            return mapRateLimit(value)
        default:
            return [unknown(value)]
        }
    }

    /// Maps one stderr line. Stderr is never parsed.
    public func map(stderr line: ProcessLine) -> AgentEvent {
        .stderr(StderrLine(text: line.text, isTruncated: line.isTruncated))
    }

    // MARK: - Mapping

    private func unknown(_ value: JSONValue) -> AgentEvent {
        .unknown(UnknownEvent(agentKind: .claude, type: Self.typeName(value), raw: value))
    }

    /// `"type"` or `"type/subtype"`, as in the mapping table.
    static func typeName(_ value: JSONValue) -> String? {
        guard let type = value["type"]?.stringValue else { return nil }
        guard let subtype = value["subtype"]?.stringValue else { return type }
        return "\(type)/\(subtype)"
    }

    private func mapSystem(_ value: JSONValue) -> [AgentEvent] {
        guard value["subtype"]?.stringValue == "init" else { return [unknown(value)] }
        return [.sessionInfo(SessionInfo(
            sessionId: value["session_id"]?.stringValue,
            model: value["model"]?.stringValue,
            workingDirectory: value["cwd"]?.stringValue,
            tools: value["tools"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            permissionMode: value["permissionMode"]?.stringValue,
            cliVersion: value["claude_code_version"]?.stringValue
        ))]
    }

    private mutating func mapAssistant(_ value: JSONValue) -> [AgentEvent] {
        let messageId = value["message"]?["id"]?.stringValue
        let parent = value["parent_tool_use_id"]?.stringValue
        var events: [AgentEvent] = []
        var texts: [String] = []
        for block in value["message"]?["content"]?.arrayValue ?? [] {
            switch block["type"]?.stringValue {
            case "text":
                let text = block["text"]?.stringValue ?? ""
                texts.append(text)
                events.append(.assistantText(AssistantText(text: text, messageId: messageId, parentToolCallId: parent)))
            case "thinking":
                events.append(.thinking(Thinking(text: block["thinking"]?.stringValue ?? "", messageId: messageId, parentToolCallId: parent)))
            case "tool_use":
                guard let id = block["id"]?.stringValue, let name = block["name"]?.stringValue else {
                    events.append(unknown(value))
                    continue
                }
                let input = block["input"] ?? .object([:])
                toolNames[id] = name
                events.append(.toolCall(ToolCall(
                    id: id,
                    name: name,
                    input: input,
                    edits: ClaudeToolEdits.edits(toolName: name, input: input),
                    parentToolCallId: parent
                )))
            default:
                let blockType = block["type"]?.stringValue
                events.append(.unknown(UnknownEvent(
                    agentKind: .claude,
                    type: blockType.map { "assistant/\($0)" } ?? "assistant",
                    raw: value
                )))
            }
        }
        if let code = value["error"]?.stringValue {
            events.append(.agentError(AgentError(message: texts.joined(separator: "\n"), code: code)))
        }
        return events
    }

    /// `can_use_tool` becomes a question (AskUserQuestion with parsable questions) or a permission request.
    /// Other subtypes and requests without a tool name stay unknown (OPEN-2).
    private mutating func mapControlRequest(_ value: JSONValue) -> [AgentEvent] {
        guard value["request"]?["subtype"]?.stringValue == "can_use_tool",
              let requestId = value["request_id"]?.stringValue,
              let request = value["request"],
              let toolName = request["tool_name"]?.stringValue
        else { return [unknown(value)] }
        // A repeated id is never shown again: its input could differ from the first request under this id. It is
        // reported, and nothing is answered automatically (B5, D15).
        guard seenRequestIds.insert(requestId).inserted else {
            // Every repeat is dropped, but the notice is shown once per session, so a looping process cannot flood the log.
            guard !duplicateNoticeShown else { return [unknown(value)] }
            duplicateNoticeShown = true
            return [unknown(value), .hostNotice(AgentError(
                message: "Claude repeated a request id. The repeated request is not shown.",
                code: HostNoticeCode.duplicateRequestId.rawValue))]
        }
        let toolCallId = request["tool_use_id"]?.stringValue
        let input = request["input"] ?? .object([:])
        if toolName == "AskUserQuestion", let questions = Self.questions(input) {
            pendingRequests[requestId] = ClaudePendingRequest(id: requestId, kind: .question, toolCallId: toolCallId, input: input)
            return [.question(UserQuestion(id: requestId, toolCallId: toolCallId, questions: questions))]
        }
        pendingRequests[requestId] = ClaudePendingRequest(id: requestId, kind: .permission, toolCallId: toolCallId, input: input)
        return [.permissionRequest(PermissionRequest(
            id: requestId,
            toolName: toolName,
            toolCallId: toolCallId,
            input: input,
            description: request["description"]?.stringValue,
            suggestions: request["permission_suggestions"]?.arrayValue ?? []
        ))]
    }

    /// The questions of an AskUserQuestion input, or `nil` if any part does not have the expected shape.
    static func questions(_ input: JSONValue) -> [Question]? {
        guard let items = input["questions"]?.arrayValue, !items.isEmpty else { return nil }
        var questions: [Question] = []
        for item in items {
            guard let text = item["question"]?.stringValue,
                  let optionValues = item["options"]?.arrayValue
            else { return nil }
            var options: [QuestionOption] = []
            for option in optionValues {
                guard let label = option["label"]?.stringValue else { return nil }
                options.append(QuestionOption(label: label, description: option["description"]?.stringValue))
            }
            questions.append(Question(
                text: text,
                header: item["header"]?.stringValue,
                multiSelect: item["multiSelect"]?.boolValue ?? false,
                options: options
            ))
        }
        return questions
    }

    /// Outcome: `is_error` decides, not `subtype`. An error after an interrupt is `interrupted` (D12).
    /// A result ends the turn, so it also drops every pending request silently.
    private mutating func mapResult(_ value: JSONValue) -> [AgentEvent] {
        guard let isError = value["is_error"]?.boolValue else { return [unknown(value)] }
        let outcome: TurnOutcome = isError ? (interruptRequested ? .interrupted : .failed) : .completed
        interruptRequested = false
        pendingRequests = [:]
        let usage = value["usage"].map { usage in
            TokenUsage(
                inputTokens: Self.int(usage["input_tokens"]),
                outputTokens: Self.int(usage["output_tokens"]),
                cacheReadInputTokens: Self.int(usage["cache_read_input_tokens"]),
                cacheCreationInputTokens: Self.int(usage["cache_creation_input_tokens"]),
                thinkingTokens: Self.int(usage["output_tokens_details"]?["thinking_tokens"])
            )
        }
        // `errors` is copied only as a string array (cancel recording); its text is not interpreted.
        let errors = value["errors"]?.arrayValue.flatMap { items -> [String]? in
            let strings = items.compactMap(\.stringValue)
            return strings.count == items.count ? strings : nil
        }
        return [.turnEnded(TurnEnd(
            outcome: outcome,
            subtype: value["subtype"]?.stringValue,
            stopReason: value["stop_reason"]?.stringValue,
            terminalReason: value["terminal_reason"]?.stringValue,
            resultText: value["result"]?.stringValue,
            errors: errors,
            costUSD: value["total_cost_usd"]?.doubleValue,
            durationMs: Self.int(value["duration_ms"]),
            apiDurationMs: Self.int(value["duration_api_ms"]),
            numTurns: Self.int(value["num_turns"]),
            usage: usage,
            sessionId: value["session_id"]?.stringValue
        ))]
    }

    /// A rate limit with a string status. Without one, the line stays unknown: no status is invented (OPEN-4).
    private func mapRateLimit(_ value: JSONValue) -> [AgentEvent] {
        guard let info = value["rate_limit_info"], let status = info["status"]?.stringValue else {
            return [unknown(value)]
        }
        let windows = (info["unifiedWindows"]?.objectValue ?? [:]).sorted { $0.key < $1.key }.map { key, window in
            RateLimitWindow(
                key: key,
                utilization: window["utilization"]?.doubleValue,
                resetsAt: Self.epochDate(window["resetsAt"]),
                status: window["status"]?.stringValue
            )
        }
        return [.rateLimit(RateLimitStatus(
            status: status,
            limitType: info["rateLimitType"]?.stringValue,
            resetsAt: Self.epochDate(info["resetsAt"]),
            windows: windows,
            isUsingOverage: info["isUsingOverage"]?.boolValue
        ))]
    }

    /// A time in epoch seconds, as the CLI sends reset times.
    static func epochDate(_ value: JSONValue?) -> Date? {
        value?.doubleValue.map { Date(timeIntervalSince1970: $0) }
    }

    static func int(_ value: JSONValue?) -> Int? {
        value?.int64Value.flatMap { Int(exactly: $0) }
    }

    private mutating func mapUser(_ value: JSONValue) -> [AgentEvent] {
        let parent = value["parent_tool_use_id"]?.stringValue
        // A string content (e.g. the replayed `/model` switch) has no blocks: it is kept as unknown, not dropped.
        guard let blocks = value["message"]?["content"]?.arrayValue else { return [unknown(value)] }
        // Details are attached only when the line holds exactly one tool result.
        let toolResultCount = blocks.filter { $0["type"]?.stringValue == "tool_result" }.count
        var events: [AgentEvent] = []
        for block in blocks {
            switch block["type"]?.stringValue {
            case "tool_result":
                guard let id = block["tool_use_id"]?.stringValue else {
                    events.append(unknown(value))
                    continue
                }
                // A result ends the request of its tool call, if Claude is still waiting on one.
                pendingRequests = pendingRequests.filter { $0.value.toolCallId != id }
                let details = toolResultCount == 1
                    ? ClaudeToolDetails.select(toolName: toolNames[id], toolUseResult: value["tool_use_result"])
                    : nil
                events.append(.toolResult(ToolResult(
                    toolCallId: id,
                    content: block["content"] ?? .null,
                    isError: block["is_error"]?.boolValue ?? false,
                    details: details,
                    parentToolCallId: parent
                )))
            case "text":
                events.append(.userMessage(UserMessage(text: block["text"]?.stringValue ?? "", isSynthetic: true)))
            default:
                let blockType = block["type"]?.stringValue
                events.append(.unknown(UnknownEvent(
                    agentKind: .claude,
                    type: blockType.map { "user/\($0)" } ?? "user",
                    raw: value
                )))
            }
        }
        return events
    }
}

/// A request that Claude waits on: a permission decision or an answer to a question.
public struct ClaudePendingRequest: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case permission
        case question
    }

    /// `control_request.request_id`.
    public let id: String
    public let kind: Kind
    /// `request.tool_use_id`, the id of the tool call that waits.
    public let toolCallId: String?
    /// The original tool input, needed to answer a question.
    public let input: JSONValue

    public init(id: String, kind: Kind, toolCallId: String?, input: JSONValue) {
        self.id = id
        self.kind = kind
        self.toolCallId = toolCallId
        self.input = input
    }
}
