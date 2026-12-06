import Foundation

// Payloads of the interaction events: approvals, questions and how they were resolved.
// Protocol-neutral. Claude's `control_request` mapping lives in S4. agy's option kinds are OPEN.

/// Kind of a permission option. An open set (ACP option kinds for agy are OPEN); unknown values are kept.
public struct PermissionOptionKind: RawRepresentable, Sendable, Hashable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let allowOnce = PermissionOptionKind(rawValue: "allowOnce")
    public static let allowAlways = PermissionOptionKind(rawValue: "allowAlways")
    public static let rejectOnce = PermissionOptionKind(rawValue: "rejectOnce")
    public static let rejectAlways = PermissionOptionKind(rawValue: "rejectAlways")
}

/// Stored as a single string, like the raw value.
extension PermissionOptionKind: Codable {
    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct PermissionOption: Sendable, Hashable, Codable {
    public var id: String
    public var label: String
    public var kind: PermissionOptionKind

    public init(id: String, label: String, kind: PermissionOptionKind) {
        self.id = id
        self.label = label
        self.kind = kind
    }
}

public struct PermissionRequest: Sendable, Hashable, Codable {
    /// Claude: `control_request.request_id`.
    public var id: String
    public var toolName: String
    /// Claude: `request.tool_use_id`, equal to the `tool_use.id` of the call (verified in the captures).
    public var toolCallId: String?
    public var input: JSONValue
    public var description: String?
    /// Claude `permission_suggestions`, kept raw (addRules, addDirectories, setMode).
    public var suggestions: [JSONValue]
    /// Empty for Claude. ACP `request_permission` options for agy (OPEN).
    public var options: [PermissionOption]

    public init(id: String, toolName: String, toolCallId: String? = nil, input: JSONValue,
                description: String? = nil, suggestions: [JSONValue] = [], options: [PermissionOption] = []) {
        self.id = id
        self.toolName = toolName
        self.toolCallId = toolCallId
        self.input = input
        self.description = description
        self.suggestions = suggestions
        self.options = options
    }
}

public struct QuestionOption: Sendable, Hashable, Codable {
    public var label: String
    public var description: String?

    public init(label: String, description: String? = nil) {
        self.label = label
        self.description = description
    }
}

public struct Question: Sendable, Hashable, Codable {
    public var text: String
    public var header: String?
    public var multiSelect: Bool
    public var options: [QuestionOption]

    public init(text: String, header: String? = nil, multiSelect: Bool = false, options: [QuestionOption] = []) {
        self.text = text
        self.header = header
        self.multiSelect = multiSelect
        self.options = options
    }
}

public struct UserQuestion: Sendable, Hashable, Codable {
    /// The request id. Claude: `control_request.request_id` of `AskUserQuestion`.
    public var id: String
    public var toolCallId: String?
    public var questions: [Question]

    public init(id: String, toolCallId: String? = nil, questions: [Question]) {
        self.id = id
        self.toolCallId = toolCallId
        self.questions = questions
    }
}

public enum ResolutionOutcome: String, Sendable, Hashable, Codable {
    case allowed, denied, answered, cancelled
}

public enum ResolutionSource: String, Sendable, Hashable, Codable {
    case user, autoRule, app
}

public struct RequestResolution: Sendable, Hashable, Codable {
    public var requestId: String
    public var outcome: ResolutionOutcome
    public var decidedBy: ResolutionSource
    /// Deny message.
    public var message: String?
    /// Question text to answer, in the shape of Claude's `updatedInput.answers`.
    public var answers: [String: String]?
    /// D7 auto rule id, if `decidedBy` is `.autoRule`.
    public var ruleId: String?
    /// What the rule said, if `decidedBy` is `.autoRule` (S7). Kept after the rule is deleted; data only.
    public var ruleSummary: RuleSummary?

    public init(requestId: String, outcome: ResolutionOutcome, decidedBy: ResolutionSource,
                message: String? = nil, answers: [String: String]? = nil, ruleId: String? = nil,
                ruleSummary: RuleSummary? = nil) {
        self.requestId = requestId
        self.outcome = outcome
        self.decidedBy = decidedBy
        self.message = message
        self.answers = answers
        self.ruleId = ruleId
        self.ruleSummary = ruleSummary
    }
}
