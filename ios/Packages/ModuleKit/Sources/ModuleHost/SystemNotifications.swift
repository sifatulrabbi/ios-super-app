import Foundation
import ModuleKit

/// iOS notification permission and delivery, as the shell uses them. The app wraps `UNUserNotificationCenter`; tests use a fake.
/// Shell-wide rather than per account: iOS has one permission for the whole app.
public protocol SystemNotifications: Sendable {
    func status() async -> PermissionStatus
    /// Shows the iOS prompt when the user hasn't decided yet. Only a module acting in context may cause this.
    func requestAuthorization() async throws -> PermissionStatus
    func schedule(requestID: String, title: String, body: String, userInfo: [String: String]) async throws
}

/// For hosts without iOS delivery, such as package tests: never granted, never prompts.
public struct NoSystemNotifications: SystemNotifications {
    public init() {}
    public func status() async -> PermissionStatus { .notDetermined }
    public func requestAuthorization() async throws -> PermissionStatus { throw ShellServiceError.notAvailableYet }
    public func schedule(requestID: String, title: String, body: String, userInfo: [String: String]) async throws {}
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

/// The iOS request for one Notification Center entry. The ID starts with the workspace ID so that logout (ISA-6) can remove
/// one account's delivered and pending alerts together; nothing removes them yet. `userInfo` carries identifiers only.
enum SystemNotificationRequest {
    static func id(workspaceID: String, notificationID: String) -> String { "\(workspaceID).\(notificationID)" }
    static func userInfo(workspaceID: String, notificationID: String) -> [String: String] {
        ["workspaceID": workspaceID, "notificationID": notificationID]
    }
}
