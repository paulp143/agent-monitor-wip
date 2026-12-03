/// Art der CLI, mit der ein Agent läuft (siehe D1 in docs/spec/v1-decisions.md).
///
/// Der `rawValue` wird in den Session-Metadaten gespeichert (D6) und darf sich nicht ändern.
public enum AgentKind: String, CaseIterable, Codable, Hashable, Sendable {
    /// Claude Code (`claude`).
    case claude
    /// Antigravity (`agy`).
    case agy
}
