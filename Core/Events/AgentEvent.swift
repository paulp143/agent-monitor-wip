import Foundation

/// One normalized session event: agent output and host lifecycle events, persisted per D6.
public enum AgentEvent: Sendable, Hashable {
    case sessionInfo(SessionInfo)              // "sessionInfo"
    case userMessage(UserMessage)              // "userMessage"
    case assistantText(AssistantText)          // "assistantText"
    case thinking(Thinking)                    // "thinking"
    case toolCall(ToolCall)                    // "toolCall"
    case toolResult(ToolResult)                // "toolResult"
    case plan(Plan)                            // "plan"
    case permissionRequest(PermissionRequest)  // "permissionRequest"
    case question(UserQuestion)                // "question"
    case requestResolved(RequestResolution)    // "requestResolved"
    case turnEnded(TurnEnd)                    // "turnEnded"
    case agentError(AgentError)                // "agentError"
    case rateLimit(RateLimitStatus)            // "rateLimit"
    case stderr(StderrLine)                    // "stderr"
    case processStarted(ProcessStart)          // "processStarted"
    case stopRequested                         // "stopRequested", data {}
    case processExited(ProcessExit)            // "processExited"
    case launchFailed(LaunchFailure)           // "launchFailed"
    case modelChanged(ModelChange)             // "modelChanged" (S8); no effect on the status
    /// An error the app itself publishes: a failed log or metadata write (`SessionStore`) or a failed prompt write
    /// (`ClaudeSession`). The only logged store notice is the log-limit marker (`host.logLimitReached`); other host
    /// notices are not logged. The CLI never produces it, so a CLI event can never carry the host origin. Its kind is "hostNotice".
    case hostNotice(AgentError)
    case unknown(UnknownEvent)                 // "unknown"

    /// Stable persisted discriminator (the strings above).
    public var kind: String {
        switch self {
        case .sessionInfo: "sessionInfo"
        case .userMessage: "userMessage"
        case .assistantText: "assistantText"
        case .thinking: "thinking"
        case .toolCall: "toolCall"
        case .toolResult: "toolResult"
        case .plan: "plan"
        case .permissionRequest: "permissionRequest"
        case .question: "question"
        case .requestResolved: "requestResolved"
        case .turnEnded: "turnEnded"
        case .agentError: "agentError"
        case .rateLimit: "rateLimit"
        case .stderr: "stderr"
        case .processStarted: "processStarted"
        case .stopRequested: "stopRequested"
        case .processExited: "processExited"
        case .launchFailed: "launchFailed"
        case .modelChanged: "modelChanged"
        case .hostNotice: "hostNotice"
        case .unknown: "unknown"
        }
    }
}

/// Encoded as `{"kind": String, "data": {...}}`.
///
/// Decoding never throws for a JSON object. An unknown kind, a missing `data` or a payload that does not
/// decode yields `.unknown(UnknownEvent(agentKind: nil, type: <kind or nil>, raw: <the whole object>))`.
/// Throws only if the value is not a JSON object.
extension AgentEvent: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, data
    }

    /// Payload of `stopRequested`: an empty object.
    private struct EmptyPayload: Codable {}

    public init(from decoder: any Decoder) throws {
        let whole = try JSONValue(from: decoder)
        guard case .object(let object) = whole else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "AgentEvent must be a JSON object")
            )
        }
        let kind = object["kind"]?.stringValue
        guard let kind, let data = object["data"] else {
            self = .unknown(UnknownEvent(agentKind: nil, type: kind, raw: whole))
            return
        }
        do {
            self = try Self.decodePayload(kind: kind, data: data)
        } catch {
            self = .unknown(UnknownEvent(agentKind: nil, type: kind, raw: whole))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        switch self {
        case .sessionInfo(let payload): try container.encode(payload, forKey: .data)
        case .userMessage(let payload): try container.encode(payload, forKey: .data)
        case .assistantText(let payload): try container.encode(payload, forKey: .data)
        case .thinking(let payload): try container.encode(payload, forKey: .data)
        case .toolCall(let payload): try container.encode(payload, forKey: .data)
        case .toolResult(let payload): try container.encode(payload, forKey: .data)
        case .plan(let payload): try container.encode(payload, forKey: .data)
        case .permissionRequest(let payload): try container.encode(payload, forKey: .data)
        case .question(let payload): try container.encode(payload, forKey: .data)
        case .requestResolved(let payload): try container.encode(payload, forKey: .data)
        case .turnEnded(let payload): try container.encode(payload, forKey: .data)
        case .agentError(let payload): try container.encode(payload, forKey: .data)
        case .rateLimit(let payload): try container.encode(payload, forKey: .data)
        case .stderr(let payload): try container.encode(payload, forKey: .data)
        case .processStarted(let payload): try container.encode(payload, forKey: .data)
        case .stopRequested: try container.encode(EmptyPayload(), forKey: .data)
        case .processExited(let payload): try container.encode(payload, forKey: .data)
        case .launchFailed(let payload): try container.encode(payload, forKey: .data)
        case .modelChanged(let payload): try container.encode(payload, forKey: .data)
        case .hostNotice(let payload): try container.encode(payload, forKey: .data)
        case .unknown(let payload): try container.encode(payload, forKey: .data)
        }
    }

    private static func decodePayload(kind: String, data: JSONValue) throws -> AgentEvent {
        let bytes = try data.serialized()
        let decoder = PersistenceCoding.makeDecoder()
        switch kind {
        case "sessionInfo": return .sessionInfo(try decoder.decode(SessionInfo.self, from: bytes))
        case "userMessage": return .userMessage(try decoder.decode(UserMessage.self, from: bytes))
        case "assistantText": return .assistantText(try decoder.decode(AssistantText.self, from: bytes))
        case "thinking": return .thinking(try decoder.decode(Thinking.self, from: bytes))
        case "toolCall": return .toolCall(try decoder.decode(ToolCall.self, from: bytes))
        case "toolResult": return .toolResult(try decoder.decode(ToolResult.self, from: bytes))
        case "plan": return .plan(try decoder.decode(Plan.self, from: bytes))
        case "permissionRequest": return .permissionRequest(try decoder.decode(PermissionRequest.self, from: bytes))
        case "question": return .question(try decoder.decode(UserQuestion.self, from: bytes))
        case "requestResolved": return .requestResolved(try decoder.decode(RequestResolution.self, from: bytes))
        case "turnEnded": return .turnEnded(try decoder.decode(TurnEnd.self, from: bytes))
        case "agentError": return .agentError(try decoder.decode(AgentError.self, from: bytes))
        case "rateLimit": return .rateLimit(try decoder.decode(RateLimitStatus.self, from: bytes))
        case "stderr": return .stderr(try decoder.decode(StderrLine.self, from: bytes))
        case "processStarted": return .processStarted(try decoder.decode(ProcessStart.self, from: bytes))
        case "stopRequested":
            _ = try decoder.decode(EmptyPayload.self, from: bytes)
            return .stopRequested
        case "processExited": return .processExited(try decoder.decode(ProcessExit.self, from: bytes))
        case "launchFailed": return .launchFailed(try decoder.decode(LaunchFailure.self, from: bytes))
        case "modelChanged": return .modelChanged(try decoder.decode(ModelChange.self, from: bytes))
        case "hostNotice": return .hostNotice(try decoder.decode(AgentError.self, from: bytes))
        case "unknown": return .unknown(try decoder.decode(UnknownEvent.self, from: bytes))
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [], debugDescription: "Unknown event kind")
            )
        }
    }
}
