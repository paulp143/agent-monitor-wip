import Foundation

/// True when a needs-you marker should be cleared at once, because the user is looking at the chat (Q7, D12).
///
/// Only the turn end, error and crash markers qualify. A permission or a question stays until it is answered, so it
/// is never cleared here, and nothing is cleared for a chat that is not visible.
public func shouldAutoAcknowledge(status: SessionStatus, isVisible: Bool) -> Bool {
    guard isVisible else { return false }
    switch status {
    case .needsYou(.turnEnded), .needsYou(.error), .needsYou(.crashed):
        return true
    case .starting, .idle, .running, .stopping, .stopped, .needsYou(.permission), .needsYou(.question):
        return false
    }
}
