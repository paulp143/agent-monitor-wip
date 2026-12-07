import Foundation

/// What the rules are evaluated against: the project of the session, its agent kind, and the path resolver.
public struct RuleContext: Sendable {
    public let project: Project
    public let agentKind: AgentKind
    public let resolver: any RulePathResolver

    public init(project: Project, agentKind: AgentKind, resolver: any RulePathResolver) {
        self.project = project
        self.agentKind = agentKind
        self.resolver = resolver
    }
}

/// Why a request asks the user (S7 plan §4). The App decides what to show; Core carries no text.
public enum AskReason: Sendable, Hashable {
    /// Not a permission request (`AskUserQuestion`).
    case notPermission
    /// The blocklist is missing, unreadable or not confirmed.
    case blocklistUnavailable
    /// The request matches a blocklist entry.
    case blocklisted(BlocklistEntry)
    /// The subject is missing or not a string, the command is compound, or the path is outside the project.
    case unshapedRequest
    /// No rule matches, or the tool has no rule shape.
    case noRule
    /// The request names the rule storage root or a rule file (B2).
    case ruleStorage
    /// The evaluation did not finish in time (B3).
    case evaluationTimedOut
}

public enum RuleVerdict: Sendable, Hashable {
    case allow(AutoRule)
    case ask(AskReason)
}

/// The decision of an auto rule for one permission request (D7, D15, S7 plan §4). Pure: no I/O apart from the path
/// resolver, and no state. The order is fixed: a request that does not match any step asks.
public enum RuleEngine {
    /// Tools whose input is a file path. Their path goes through the resolver.
    private static let fileTools: Set<String> = ["Read", "Edit"]
    /// Tools that have no subject. A rule for them has no pattern.
    private static let nameOnlyTools: Set<String> = ["Task", "TodoWrite", "BashOutput"]

    public static func evaluate(
        _ request: PermissionRequest,
        context: RuleContext,
        rules: [AutoRule],
        blocklist: Blocklist?,
        storageGuard: RuleStorageGuard? = nil
    ) -> RuleVerdict {
        // 1. Only permission requests; questions always ask.
        guard request.toolName != "AskUserQuestion" else { return .ask(.notPermission) }
        // 2. Without a confirmed blocklist nothing is automatic.
        guard let blocklist else { return .ask(.blocklistUnavailable) }

        let relativePath: String? = fileTools.contains(request.toolName)
            ? request.input["file_path"]?.stringValue.flatMap { context.resolver.relativePath($0, root: context.project.path) }
            : nil
        // 3. The blocklist wins over every rule.
        if let entry = blocklist.match(request, relativePath: relativePath) {
            return .ask(.blocklisted(entry))
        }
        // 3a. The rule storage always asks, even with an exact rule (B2). nil only in tests that do not concern B2.
        // The resolved path is checked too: a symlink inside the project that points into the storage has a harmless
        // name, but its resolved path is inside the project and names the storage root.
        if let storageGuard {
            let subject: String? = request.toolName == "Bash"
                ? request.input["command"]?.stringValue
                : (request.input["file_path"]?.stringValue ?? request.input["notebook_path"]?.stringValue)
            if let subject, storageGuard.names(subject) {
                return .ask(.ruleStorage)
            }
            if let relativePath, storageGuard.names(relativePath) {
                return .ask(.ruleStorage)
            }
        }

        // 4. Shape guards. The raw command is checked for compound syntax before it is trimmed for matching.
        var command: String?
        switch request.toolName {
        case "Bash":
            guard let raw = request.input["command"]?.stringValue, !CommandShape.isCompound(raw) else {
                return .ask(.unshapedRequest)
            }
            command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        case "Read", "Edit":
            guard relativePath != nil else { return .ask(.unshapedRequest) }
        case let name where nameOnlyTools.contains(name):
            break
        default:
            return .ask(.noRule)
        }

        // 5. Project rules first, then agent-type rules, oldest first.
        let applicable = rules
            .filter { $0.toolName == request.toolName && appliesHere($0.scope, context) }
            .sorted { lhs, rhs in
                let lhsRank = rank(lhs.scope), rhsRank = rank(rhs.scope)
                return lhsRank != rhsRank ? lhsRank < rhsRank : lhs.createdAt < rhs.createdAt
            }
        for rule in applicable where matches(rule, command: command, relativePath: relativePath) {
            return .allow(rule)
        }
        // 6. Nothing matches: ask.
        return .ask(.noRule)
    }

    private static func appliesHere(_ scope: RuleScope, _ context: RuleContext) -> Bool {
        switch scope {
        case .project(let project): project == context.project
        case .agentKind(let kind): kind == context.agentKind
        }
    }

    private static func rank(_ scope: RuleScope) -> Int {
        switch scope {
        case .project: 0
        case .agentKind: 1
        }
    }

    private static func matches(_ rule: AutoRule, command: String?, relativePath: String?) -> Bool {
        switch rule.toolName {
        case "Bash":
            guard let pattern = rule.pattern, let command,
                  let glob = RuleGlob(pattern: pattern, mode: .command) else { return false }
            return glob.matches(command)
        case "Read", "Edit":
            guard let pattern = rule.pattern, let relativePath,
                  let glob = RuleGlob(pattern: pattern, mode: .path) else { return false }
            return glob.matches(relativePath)
        default:
            return nameOnlyTools.contains(rule.toolName) && rule.pattern == nil
        }
    }
}
