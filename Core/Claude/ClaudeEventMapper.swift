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

    public init() {}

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

    private mutating func mapUser(_ value: JSONValue) -> [AgentEvent] {
        let parent = value["parent_tool_use_id"]?.stringValue
        var events: [AgentEvent] = []
        for block in value["message"]?["content"]?.arrayValue ?? [] {
            switch block["type"]?.stringValue {
            case "tool_result":
                guard let id = block["tool_use_id"]?.stringValue else {
                    events.append(unknown(value))
                    continue
                }
                events.append(.toolResult(ToolResult(
                    toolCallId: id,
                    content: block["content"] ?? .null,
                    isError: block["is_error"]?.boolValue ?? false,
                    details: nil,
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
