/// Kind of CLI an agent runs with (see D1 in docs/spec/v1-decisions.md).
///
/// The `rawValue` is stored in the session metadata (D6) and must never change.
public enum AgentKind: String, CaseIterable, Codable, Hashable, Sendable {
    /// Claude Code (`claude`).
    case claude
    /// Antigravity (`agy`).
    case agy
}
