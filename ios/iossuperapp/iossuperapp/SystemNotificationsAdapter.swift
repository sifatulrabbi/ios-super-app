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

    func removeAll(withPrefix prefix: String) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications().map(\.request.identifier).filter { $0.hasPrefix(prefix) }
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
        center.removeDeliveredNotifications(withIdentifiers: delivered)
        center.removePendingNotificationRequests(withIdentifiers: pending)
    }

    func remove(requestID: String) async {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [requestID])
        center.removePendingNotificationRequests(withIdentifiers: [requestID])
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

/// Shows a banner for a notification that arrives while the app is open (the Notification Center already has the entry),
/// and holds a tapped one until the shell is unlocked on its account.
/// The app's entry point owns the one instance iOS calls (the notification center's delegate is weak) and passes it down.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    /// Where taps wait; the same instance the shell's Home reads.
    nonisolated let routes: PendingNotificationRoute

    nonisolated init(routes: PendingNotificationRoute) {
        self.routes = routes
        super.init()
    }

    /// Set by the root view: true only on Home, after the PIN.
    nonisolated private let unlocked = Mutex(false)

    nonisolated func setUnlocked(_ value: Bool) { unlocked.withLock { $0 = value } }
    nonisolated var isUnlocked: Bool { unlocked.withLock { $0 } }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        Self.options(unlocked: isUnlocked)
    }

    /// A tap never routes here: it is held, and Home routes it after the PIN.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        await receiveTap(userInfo: response.notification.request.content.userInfo)
    }

    /// The tap's handling without iOS's response object, which tests can't build.
    nonisolated func receiveTap(userInfo: [AnyHashable: Any]) async {
        guard let tapped = PendingNotification(userInfo: userInfo) else { return }
        await MainActor.run { routes.hold(tapped) }
    }

    /// No banner over the PIN screen: a module's title and body would show before the user unlocked. It still goes to the list.
    nonisolated static func options(unlocked: Bool) -> UNNotificationPresentationOptions {
        unlocked ? [.banner, .list] : [.list]
    }
}
