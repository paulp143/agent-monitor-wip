import AgentMonitorCore
import AppKit
import Foundation
import os
import UserNotifications

/// macOS notifications for sessions that need the user (D3). The text is the session name and the reason only (Q4).
///
/// The permission is asked once, at the first session creation (Q3). When it is denied or fails, the fallback is the
/// Dock badge with the number of needs-you sessions and a bounce of the Dock icon (OPEN-1). The authorization status
/// and any error are logged with `os.Logger`.
@MainActor
final class Notifier {
    private let logger = Logger(subsystem: "agent-monitor-whip", category: "notifications")
    private var authorized = false

    /// Reads the authorization status without prompting. Called at launch, so that a permission granted in an earlier
    /// run is used at once; the prompt itself stays at the first session creation (Q3).
    func refreshAuthorization() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorized = Self.isAuthorized(settings.authorizationStatus)
        logger.info("Notification authorization read at launch, status: \(settings.authorizationStatus.rawValue, privacy: .public)")
    }

    /// Asks for the permission if it was never asked. Records the status in the log.
    func requestAuthorizationIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined:
            do {
                authorized = try await center.requestAuthorization(options: [.alert, .sound])
                logger.info("Notification authorization requested, granted: \(self.authorized, privacy: .public)")
            } catch {
                authorized = false
                logger.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            }
        case .authorized, .provisional, .ephemeral:
            authorized = true
            logger.info("Notifications already authorized")
        default:
            authorized = false
            logger.info("Notifications not authorized, status: \(settings.authorizationStatus.rawValue, privacy: .public)")
        }
    }

    /// Posts a notification for a session. Without authorization the Dock icon bounces instead.
    func post(sessionName: String, reason: NeedsYouReason, id: SessionID) {
        guard authorized else {
            NSApp.requestUserAttention(.informationalRequest)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = sessionName
        content.body = Self.body(for: reason)
        content.userInfo = ["session": id.description]
        let request = UNNotificationRequest(
            identifier: "\(id.description)-\(UUID().uuidString)", content: content, trigger: nil
        )
        let logger = self.logger
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                logger.error("Posting a notification failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Removes the delivered notifications of a deleted session. They are matched by the `session` user info.
    func removeDelivered(for id: SessionID) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let identifiers = delivered
            .filter { $0.request.content.userInfo["session"] as? String == id.description }
            .map { $0.request.identifier }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    /// The Dock badge: the number of sessions that need the user. Kept current in both modes.
    func updateBadge(count: Int) {
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    /// True for the statuses that allow banners. `.denied` and `.notDetermined` do not.
    static func isAuthorized(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: true
        case .notDetermined, .denied: false
        @unknown default: false
        }
    }

    static func body(for reason: NeedsYouReason) -> String {
        switch reason {
        case .permission: "Wartet auf Freigabe"
        case .question: "Wartet auf Antwort"
        case .turnEnded: "Wartet auf Eingabe"
        case .crashed: "Unerwartet beendet"
        case .error: "Fehler"
        }
    }
}
