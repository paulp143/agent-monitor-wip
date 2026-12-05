import Foundation

/// Decides when a session that needs the user should be announced (D3). Pure: the App posts the notification.
///
/// A reason is announced once per stay in `needsYou`: when the session enters `needsYou`, or when its reason
/// changes. A visible chat is marked as announced without a notification, so the same reason does not fire later.
public struct NotificationTrigger: Sendable {
    /// The reason that was last seen for each session; nil entries are removed when the session leaves `needsYou`.
    private var seen: [SessionID: NeedsYouReason] = [:]

    public init() {}

    /// Drops the remembered reason of a deleted session (S6 item 1), so that no state outlives the session.
    public mutating func forget(_ id: SessionID) {
        seen[id] = nil
    }

    /// Returns the reason when `new` enters `needsYou` or changes its reason and the reason was not seen yet.
    /// Returns nil when the chat is visible (`isVisible`: app frontmost and this chat selected) or nothing changed.
    public mutating func evaluate(_ id: SessionID, from old: SessionStatus?, to new: SessionStatus, isVisible: Bool) -> NeedsYouReason? {
        guard let reason = new.needsYouReason else {
            seen[id] = nil
            return nil
        }
        guard seen[id] != reason, old?.needsYouReason != reason else {
            return nil
        }
        seen[id] = reason
        return isVisible ? nil : reason
    }
}
