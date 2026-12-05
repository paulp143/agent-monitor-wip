import Foundation

/// Stable code of a host lifecycle notice in the chat. The App maps each code to its UI text; Core carries no UI text.
/// The raw values are persisted-stable: do not rename them.
public enum LifecycleNoticeCode: String, Sendable, Hashable, Codable, CaseIterable {
    /// The agent process was started (`processStarted`).
    case processStarted
    /// A stop was requested (`stopRequested`).
    case stopRequested
    /// The agent process ended (`processExited`).
    case processExited
}
