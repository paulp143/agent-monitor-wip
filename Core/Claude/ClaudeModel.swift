import Foundation

/// The models offered for a new session (S6, Q4). The raw values are CLI aliases, not pinned model ids, so the list
/// does not age with model releases. Stored in the metadata as the raw value; an absent value means the CLI default.
public enum ClaudeModel: String, Sendable, Hashable, CaseIterable {
    case opus, sonnet, haiku
}
