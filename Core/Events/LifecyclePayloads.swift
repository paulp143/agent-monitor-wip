import Foundation

// Payloads of the lifecycle events: turn outcome, errors, rate limits, stderr, process start and failure,
// and the fallback for anything an adapter does not map.

/// Outcome of a turn. The adapter decides: Claude takes `is_error`, not `subtype` (error_model fixture).
public enum TurnOutcome: String, Sendable, Hashable, Codable {
    case completed, failed, interrupted
}

public struct TokenUsage: Sendable, Hashable, Codable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cacheReadInputTokens: Int?
    public var cacheCreationInputTokens: Int?
    public var thinkingTokens: Int?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, cacheReadInputTokens: Int? = nil,
                cacheCreationInputTokens: Int? = nil, thinkingTokens: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadInputTokens = cacheReadInputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.thinkingTokens = thinkingTokens
    }
}

public struct TurnEnd: Sendable, Hashable, Codable {
    public var outcome: TurnOutcome
    public var subtype: String?
    public var stopReason: String?
    public var terminalReason: String?
    public var resultText: String?
    public var errors: [String]?
    public var costUSD: Double?
    public var durationMs: Int?
    public var apiDurationMs: Int?
    public var numTurns: Int?
    public var usage: TokenUsage?
    public var sessionId: String?

    public init(outcome: TurnOutcome, subtype: String? = nil, stopReason: String? = nil, terminalReason: String? = nil,
                resultText: String? = nil, errors: [String]? = nil, costUSD: Double? = nil, durationMs: Int? = nil,
                apiDurationMs: Int? = nil, numTurns: Int? = nil, usage: TokenUsage? = nil, sessionId: String? = nil) {
        self.outcome = outcome
        self.subtype = subtype
        self.stopReason = stopReason
        self.terminalReason = terminalReason
        self.resultText = resultText
        self.errors = errors
        self.costUSD = costUSD
        self.durationMs = durationMs
        self.apiDurationMs = apiDurationMs
        self.numTurns = numTurns
        self.usage = usage
        self.sessionId = sessionId
    }
}

public struct AgentError: Sendable, Hashable, Codable {
    public var message: String
    /// For example `"model_not_found"`.
    public var code: String?

    public init(message: String, code: String? = nil) {
        self.message = message
        self.code = code
    }
}

public struct RateLimitStatus: Sendable, Hashable, Codable {
    public var status: String
    public var limitType: String?
    /// The reset time of `limitType` (epoch seconds in the CLI). Filled since S8.
    public var resetsAt: Date?
    /// The unified windows (`five_hour`, `seven_day`, and any other key the CLI sends), sorted by key (S8).
    public var windows: [RateLimitWindow]
    /// Whether the account is using overage (S8). nil if the CLI did not say.
    public var isUsingOverage: Bool?

    public init(status: String, limitType: String? = nil, resetsAt: Date? = nil,
                windows: [RateLimitWindow] = [], isUsingOverage: Bool? = nil) {
        self.status = status
        self.limitType = limitType
        self.resetsAt = resetsAt
        self.windows = windows
        self.isUsingOverage = isUsingOverage
    }
}

/// One unified window of a rate limit (S8). Units are the CLI's: `utilization` is a fraction (0.15 = 15 %), as recorded
/// in T0 for claude 2.1.318. Every field is optional, so a window the CLI changes still maps.
public struct RateLimitWindow: Sendable, Hashable, Codable {
    public var key: String
    public var utilization: Double?
    public var resetsAt: Date?
    public var status: String?

    public init(key: String, utilization: Double? = nil, resetsAt: Date? = nil, status: String? = nil) {
        self.key = key
        self.utilization = utilization
        self.resetsAt = resetsAt
        self.status = status
    }
}

/// The newest rate limit event of any session, with the session that reported it (S8). Memory only: limits belong to
/// the account, so the usage view shows the last event this run received.
public struct UsageState: Sendable, Hashable {
    public let status: RateLimitStatus
    public let receivedAt: Date
    public let sessionId: SessionID

    public init(status: RateLimitStatus, receivedAt: Date, sessionId: SessionID) {
        self.status = status
        self.receivedAt = receivedAt
        self.sessionId = sessionId
    }
}

public struct StderrLine: Sendable, Hashable, Codable {
    public var text: String
    public var isTruncated: Bool

    public init(text: String, isTruncated: Bool = false) {
        self.text = text
        self.isTruncated = isTruncated
    }
}

public struct ProcessStart: Sendable, Hashable, Codable {
    /// CLI session id passed to `--resume` or `--conversation`; `nil` for a new session.
    public var resumedSessionId: String?

    public init(resumedSessionId: String? = nil) {
        self.resumedSessionId = resumedSessionId
    }
}

public struct LaunchFailure: Sendable, Hashable, Codable {
    public var message: String

    public init(message: String) {
        self.message = message
    }
}

/// Anything an adapter does not map, with the complete raw object. Nothing is dropped.
public struct UnknownEvent: Sendable, Hashable, Codable {
    /// `nil` when the record was read from the JSONL and its kind is unknown.
    public var agentKind: AgentKind?
    /// Claude: `"type"` or `"type/subtype"`. Persisted: the unknown kind string.
    public var type: String?
    public var raw: JSONValue

    public init(agentKind: AgentKind?, type: String?, raw: JSONValue) {
        self.agentKind = agentKind
        self.type = type
        self.raw = raw
    }
}

/// A model switch of a session (S8): the model aliases before and after (`ClaudeModel` raw values). `from` is nil if the
/// session had no stored model (the CLI default).
public struct ModelChange: Sendable, Hashable, Codable {
    public let from: String?
    public let to: String

    public init(from: String?, to: String) {
        self.from = from
        self.to = to
    }
}
