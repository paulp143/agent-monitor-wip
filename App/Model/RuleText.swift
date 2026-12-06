import AgentMonitorCore

/// German texts of the auto rules (S7). Core carries data only (`RuleSummary`, `RuleFile` states); the words are here.
enum RuleText {
    /// The label of an automatic allow, e.g. „Automatisch erlaubt – Regel: Bash · `git status` (Projekt)“.
    static func autoAllowLabel(_ summary: RuleSummary?) -> String {
        guard let summary else { return "Automatisch erlaubt" }
        var text = "Automatisch erlaubt – Regel: \(summary.toolName)"
        if let pattern = summary.pattern {
            text += " · `\(pattern)`"
        }
        return text + (summary.scope == .project ? " (Projekt)" : " (Alle Claude-Sessions)")
    }

    /// The scope as a line of text, e.g. „Dieses Projekt (Sylvr)“.
    static func scopeTitle(projectName: String) -> String {
        "Dieses Projekt (\(projectName))"
    }

    /// One blocklist entry as shown to the user, e.g. „Bash · rm“ or „Edit · .git/**“.
    static func blocklistEntry(_ entry: BlocklistEntry) -> String {
        guard let pattern = entry.pattern else { return entry.toolName }
        return "\(entry.toolName) · \(pattern)"
    }

    /// Tools that can get an allow rule (S7): Bash, Read and Edit with a pattern, and the name-only tools.
    static let ruleToolNames: Set<String> = ["Bash", "Read", "Edit", "Task", "TodoWrite", "BashOutput"]
    /// The tools whose rule has a pattern.
    static let patternToolNames: Set<String> = ["Bash", "Read", "Edit"]
}
