import Foundation
import Synchronization
import ModuleKit
import ModuleHost
import UserNotifications

/// iOS notifications through `UNUserNotificationCenter`. Local notifications need no entitlement or usage string.
nonisolated struct UserNotificationsAdapter: SystemNotifications {
    func status() async -> PermissionStatus {
        Self.status(of: await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
    }

    func requestAuthorization() async throws -> PermissionStatus {
        // iOS shows its prompt only while undecided; afterwards this just returns the standing answer.
        _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        return await status()
    }

    func schedule(requestID: String, title: String, body: String, userInfo: [String: String]) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = userInfo
        try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: requestID, content: content, trigger: nil))
    }

    static func status(of authorization: UNAuthorizationStatus) -> PermissionStatus {
        switch authorization {
        case .authorized, .provisional, .ephemeral: .granted
        case .denied: .denied
        case .notDetermined: .notDetermined
        @unknown default: .notDetermined
        }
    }
}

/// Shows a banner for a notification that arrives while the app is open; the Notification Center already has the entry.
/// Tap routing joins it in ISA-10's third slice.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationPresenter()

    /// Set by the root view: true only on Home, after the PIN.
    nonisolated private let unlocked = Mutex(false)

    nonisolated func setUnlocked(_ value: Bool) { unlocked.withLock { $0 = value } }
    nonisolated var isUnlocked: Bool { unlocked.withLock { $0 } }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        Self.options(unlocked: isUnlocked)
    }

    /// No banner over the PIN screen: a module's title and body would show before the user unlocked. It still goes to the list.
    nonisolated static func options(unlocked: Bool) -> UNNotificationPresentationOptions {
        unlocked ? [.banner, .list] : [.list]
    }
}
