import UserNotifications

/// Thin wrapper around UNUserNotificationCenter for the menu-bar agent's
/// user-facing alerts (mount / unmount / disconnect / transfer results).
/// An accessory app posts notifications the same way any app does.
final class Notifier {
    static let shared = Notifier()
    private init() {}

    /// Called on the main queue with the message text when notifications are
    /// denied, so the app can show the same text in the menu.
    var onSuppressed: ((String) -> Void)?

    func requestAuthorization() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    func post(_ id: String, title: String, message: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            if settings.authorizationStatus == .denied {
                DispatchQueue.main.async { self?.onSuppressed?(message) }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = message
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
}