import AppKit
import UserNotifications

/// macOS notifications for a session that finished or waits for an answer while Mieru is
/// not in front. Turning them off is done in System Settings > Notifications.
final class Notify: NSObject, UNUserNotificationCenterDelegate {
    private static let shared = Notify()
    /// Opens the session a clicked notification is about.
    private var open: (String) -> Void = { _ in }

    /// Asks for permission at launch, while the person is there to answer: a prompt that
    /// goes unanswered counts as "not allowed".
    static func start(open: @escaping (String) -> Void) {
        shared.open = open
        let center = UNUserNotificationCenter.current()
        center.delegate = shared
        center.requestAuthorization(options: [.alert, .sound]) { _, error in
            if let e = error { NSLog("Notification not allowed: %@", e.localizedDescription) }
        }
    }

    /// One notification per session: a newer one replaces the older.
    static func post(_ title: String, _ body: String, session: String) {
        guard !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: session, content: content, trigger: nil)) {
            if let e = $0 { NSLog("Notification failed: %@", e.localizedDescription) }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let session = response.notification.request.identifier
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            self.open(session)
            done()
        }
    }
}
