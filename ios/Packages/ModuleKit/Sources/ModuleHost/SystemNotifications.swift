import Foundation
import ModuleKit

/// iOS notification permission and delivery, as the shell uses them. The app wraps `UNUserNotificationCenter`; tests use a fake.
/// Shell-wide rather than per account: iOS has one permission for the whole app.
public protocol SystemNotifications: Sendable {
    func status() async -> PermissionStatus
    /// Shows the iOS prompt when the user hasn't decided yet. Only a module acting in context may cause this.
    func requestAuthorization() async throws -> PermissionStatus
    func schedule(requestID: String, title: String, body: String, userInfo: [String: String]) async throws
    /// Removes delivered and pending alerts whose request ID starts with `prefix`: one account's, on sign-out.
    func removeAll(withPrefix prefix: String) async
    /// Removes the one alert with exactly this request ID, delivered or pending.
    func remove(requestID: String) async
}

/// For hosts without iOS delivery, such as package tests: never granted, never prompts.
public struct NoSystemNotifications: SystemNotifications {
    public init() {}
    public func status() async -> PermissionStatus { .notDetermined }
    public func requestAuthorization() async throws -> PermissionStatus { throw ShellServiceError.notAvailableYet }
    public func schedule(requestID: String, title: String, body: String, userInfo: [String: String]) async throws {}
    public func removeAll(withPrefix prefix: String) async {}
    public func remove(requestID: String) async {}
}

/// The permission service a module sees. A module asking while it runs is the only way the shell ever prompts.
struct RunPermissionService: ModulePermissionService {
    let run: ModuleRun
    let system: any SystemNotifications

    func status(of permission: SystemPermission) async -> PermissionStatus {
        switch permission {
        case .notifications: await system.status()
        }
    }

    func request(_ permission: SystemPermission) async throws -> PermissionStatus {
        guard !run.isClosed else { throw PermissionError.runClosed }
        switch permission {
        case .notifications: return try await system.requestAuthorization()
        }
    }
}

/// The iOS request for one Notification Center entry. The ID starts with the workspace ID so that sign-out removes one
/// account's delivered and pending alerts together. `userInfo` carries identifiers only.
/// The app reads taps back with `parse`, so the format lives in one place.
public enum SystemNotificationRequest {
    private static let workspaceKey = "workspaceID"
    private static let notificationKey = "notificationID"

    public static func id(workspaceID: String, notificationID: String) -> String { "\(workspaceID).\(notificationID)" }

    /// Every alert of one account starts with this.
    public static func accountPrefix(workspaceID: String) -> String { "\(workspaceID)." }

    public static func userInfo(workspaceID: String, notificationID: String) -> [String: String] {
        [workspaceKey: workspaceID, notificationKey: notificationID]
    }

    /// The identifiers in a tapped notification, or nil when it isn't one of the shell's.
    public static func parse(_ userInfo: [AnyHashable: Any]) -> (workspaceID: String, notificationID: String)? {
        guard let workspaceID = userInfo[workspaceKey] as? String, let notificationID = userInfo[notificationKey] as? String else { return nil }
        return (workspaceID, notificationID)
    }
}
