import Foundation

// Payloads of the conversation events. Protocol-neutral: the Claude mapping lives in S4.

/// Claude `system/init`. Emitted once per turn, so applying it twice must be harmless.
public struct SessionInfo: Sendable, Hashable, Codable {
    public var sessionId: String?
    public var model: String?
    public var workingDirectory: String?
    public var tools: [String]
    public var permissionMode: String?
    public var cliVersion: String?

    public init(sessionId: String? = nil, model: String? = nil, workingDirectory: String? = nil,
                tools: [String] = [], permissionMode: String? = nil, cliVersion: String? = nil) {
        self.sessionId = sessionId
        self.model = model
        self.workingDirectory = workingDirectory
        self.tools = tools
        self.permissionMode = permissionMode
        self.cliVersion = cliVersion
    }
}

/// Present when a message came through the control channel (D17). `callerSession`: the Sylvr session whose process tree
/// made the call, if it could be detected (best effort).
public struct ControlOrigin: Sendable, Hashable, Codable {
    public var callerSession: SessionID?

    public init(callerSession: SessionID? = nil) {
        self.callerSession = callerSession
    }
}

public struct UserMessage: Sendable, Hashable, Codable {
    /// The exact text that was sent to Claude. For a skill it is the expanded prompt (S8).
    public var text: String
    /// `true` when the CLI produced the message, for example the notice after an interrupt.
    public var isSynthetic: Bool
    /// The skill this message ran, as a label for the transcript (S8). `text` is what was sent.
    public var skill: SkillUse?
    /// Set when the message came through the control channel (D17). Absent in older log lines.
    public var control: ControlOrigin?

    public init(text: String, isSynthetic: Bool = false, skill: SkillUse? = nil, control: ControlOrigin? = nil) {
        self.text = text
        self.isSynthetic = isSynthetic
        self.skill = skill
        self.control = control
    }
}

/// A project skill that a message ran: its name and the arguments after `/name` (S8).
public struct SkillUse: Sendable, Hashable, Codable {
    public let name: String
    public let arguments: String

    public init(name: String, arguments: String) {
        self.name = name
        self.arguments = arguments
    }
}

public struct AssistantText: Sendable, Hashable, Codable {
    public var text: String
    public var messageId: String?
    public var parentToolCallId: String?

    public init(text: String, messageId: String? = nil, parentToolCallId: String? = nil) {
        self.text = text
        self.messageId = messageId
        self.parentToolCallId = parentToolCallId
    }
}

/// Model reasoning. The text may be empty: Claude 2.1.318 sends empty thinking text plus a signature.
public struct Thinking: Sendable, Hashable, Codable {
    public var text: String
    public var messageId: String?
    public var parentToolCallId: String?

    public init(text: String, messageId: String? = nil, parentToolCallId: String? = nil) {
        self.text = text
        self.messageId = messageId
        self.parentToolCallId = parentToolCallId
    }
}

public struct TextReplacement: Sendable, Hashable, Codable {
    /// `nil` for a new file or a full overwrite.
    public var oldText: String?
    public var newText: String

    public init(oldText: String?, newText: String) {
        self.oldText = oldText
        self.newText = newText
    }
}

public struct FileEdit: Sendable, Hashable, Codable {
    public var path: String
    public var replacements: [TextReplacement]

    public init(path: String, replacements: [TextReplacement]) {
        self.path = path
        self.replacements = replacements
    }
}

public struct ToolCall: Sendable, Hashable, Codable {
    public var id: String
    public var name: String
    public var input: JSONValue
    /// Proposed file edits, derived by the adapter (Claude: Edit, MultiEdit, Write). `[]` for other tools.
    public var edits: [FileEdit]
    public var parentToolCallId: String?

    public init(id: String, name: String, input: JSONValue, edits: [FileEdit] = [], parentToolCallId: String? = nil) {
        self.id = id
        self.name = name
        self.input = input
        self.edits = edits
        self.parentToolCallId = parentToolCallId
    }
}

public struct ToolResult: Sendable, Hashable, Codable {
    public var toolCallId: String
    /// As delivered: a string, or an array of blocks.
    public var content: JSONValue
    public var isError: Bool
    /// Structured extra result (Claude: `tool_use_result`). The adapter decides what to keep.
    public var details: JSONValue?
    public var parentToolCallId: String?

    public init(toolCallId: String, content: JSONValue, isError: Bool, details: JSONValue? = nil,
                parentToolCallId: String? = nil) {
        self.toolCallId = toolCallId
        self.content = content
        self.isError = isError
        self.details = details
        self.parentToolCallId = parentToolCallId
    }

    /// A string content is returned as it is. For an array, the `text` of all blocks with type `"text"`
    /// is joined with newlines. Anything else, or an array without text blocks, gives `nil`.
    public var text: String? {
        switch content {
        case .string(let value):
            return value
        case .array(let blocks):
            let texts = blocks.compactMap { block -> String? in
                guard block["type"]?.stringValue == "text" else { return nil }
                return block["text"]?.stringValue
            }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        default:
            return nil
        }
    }
}

/// Status of a plan entry. An open set: unknown values are kept as they are.
public struct PlanEntryStatus: RawRepresentable, Sendable, Hashable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let pending = PlanEntryStatus(rawValue: "pending")
    public static let inProgress = PlanEntryStatus(rawValue: "inProgress")
    public static let completed = PlanEntryStatus(rawValue: "completed")
}

/// Stored as a single string, like the raw value.
extension PlanEntryStatus: Codable {
    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct PlanEntry: Sendable, Hashable, Codable {
    public var content: String
    public var status: PlanEntryStatus
    public var priority: String?

    public init(content: String, status: PlanEntryStatus, priority: String? = nil) {
        self.content = content
        self.status = status
        self.priority = priority
    }
}

/// A full plan snapshot. Each plan event replaces the previous plan (D9).
public struct Plan: Sendable, Hashable, Codable {
    public var entries: [PlanEntry]

    public init(entries: [PlanEntry]) {
        self.entries = entries
    }
}
