import Foundation

/// Where an auto rule applies (D7, S7 plan §5). A project scope holds the canonical project (D10); an agent-type scope
/// applies to every session of that kind, with paths relative to each session's own project.
public enum RuleScope: Sendable, Hashable {
    case project(Project)
    case agentKind(AgentKind)
}

/// Stored as `{"kind": "project", "project": "<path>"}` or `{"kind": "agentKind", "agentKind": "claude"}`.
extension RuleScope: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, project, agentKind
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "project":
            self = .project(try container.decode(Project.self, forKey: .project))
        case "agentKind":
            self = .agentKind(try container.decode(AgentKind.self, forKey: .agentKind))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "Unknown rule scope")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .project(let project):
            try container.encode("project", forKey: .kind)
            try container.encode(project, forKey: .project)
        case .agentKind(let kind):
            try container.encode("agentKind", forKey: .kind)
            try container.encode(kind, forKey: .agentKind)
        }
    }
}

/// An allow rule (D7). The only action of a rule is allow. `pattern` is required for Bash, Read and Edit (D15); the
/// name-only tools have none.
public struct AutoRule: Sendable, Hashable, Codable, Identifiable {
    /// A UUID string, created when the rule is saved. Logged with every automatic allow.
    public let id: String
    /// The exact tool name (case-sensitive).
    public let toolName: String
    /// A command pattern for Bash, a relative path pattern for Read and Edit, nil for a name-only tool.
    public let pattern: String?
    public let scope: RuleScope
    public let createdAt: Date

    public init(id: String, toolName: String, pattern: String?, scope: RuleScope, createdAt: Date) {
        self.id = id
        self.toolName = toolName
        self.pattern = pattern
        self.scope = scope
        self.createdAt = createdAt
    }

    /// The data the log keeps for an automatic allow. It stays readable after the rule is deleted.
    public var summary: RuleSummary {
        let summaryScope: RuleSummaryScope
        switch scope {
        case .project: summaryScope = .project
        case .agentKind: summaryScope = .agentKind
        }
        return RuleSummary(toolName: toolName, pattern: pattern, scope: summaryScope)
    }
}

/// The scope kind of a rule summary.
public enum RuleSummaryScope: String, Sendable, Hashable, Codable {
    case project, agentKind
}

/// What a `requestResolved` for an automatic allow records about its rule (S7, Q1 B). It contains data only; the App
/// formats the label.
public struct RuleSummary: Sendable, Hashable, Codable {
    public let toolName: String
    public let pattern: String?
    public let scope: RuleSummaryScope

    public init(toolName: String, pattern: String?, scope: RuleSummaryScope) {
        self.toolName = toolName
        self.pattern = pattern
        self.scope = scope
    }
}
