import AgentMonitorCore
import AppKit
import UserNotifications

/// Quit handling (D5) and notification clicks. A click on a notification opens its chat.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Set by the App once the model exists.
    var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        Task {
            await model.quit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Shows the banner even while the app is in front: the chat may be another one than the selected one.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let text = response.notification.request.content.userInfo["session"] as? String
        completionHandler()
        guard let text, let uuid = UUID(uuidString: text) else { return }
        let id = SessionID(uuid: uuid)
        Task { @MainActor in
            NSApp.activate()
            // A notification for a deleted session only brings the window forward.
            guard model?.snapshots[id] != nil else { return }
            model?.selection = id
        }
    }
}
