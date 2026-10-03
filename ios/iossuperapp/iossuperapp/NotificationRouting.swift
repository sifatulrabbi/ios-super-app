import Foundation
import Observation
import ModuleHost
import ModuleKit

/// A notification the user tapped in iOS, held until the shell is unlocked on its account.
nonisolated struct PendingNotification: Equatable, Sendable {
    let workspaceID: String
    let notificationID: String

    /// Reads the identifiers the shell put in the iOS request. Anything else (or a malformed ID) is ignored.
    init?(userInfo: [AnyHashable: Any]) {
        guard let ids = SystemNotificationRequest.parse(userInfo), ULID.isCanonical(ids.workspaceID), ULID.isCanonical(ids.notificationID) else { return nil }
        self.init(workspaceID: ids.workspaceID, notificationID: ids.notificationID)
    }

    init(workspaceID: String, notificationID: String) {
        self.workspaceID = workspaceID
        self.notificationID = notificationID
    }
}

/// Where a tapped notification waits. Only Home takes it, and Home exists only after the PIN, so routing always comes after
/// unlocking. A tap made while locked, or before launch finished, waits here until then.
/// The app's entry point makes one and hands it to the notification presenter and the shell.
@MainActor @Observable final class PendingNotificationRoute {
    enum Decision: Equatable {
        case none
        case route(notificationID: String)
        /// The notification belongs to another account on this iPhone. It stays held for that account's Home.
        case otherAccount
    }

    private(set) var pending: PendingNotification?

    func hold(_ notification: PendingNotification) { pending = notification }

    /// Called by Home for the unlocked workspace. Its own account's tap is taken, once; another account's stays held, so it
    /// still routes when that account unlocks (a decision flagged for review in ISA-26).
    func take(forHomeOf workspaceID: String) -> Decision {
        guard let pending else { return .none }
        guard pending.workspaceID == workspaceID else { return .otherAccount }
        self.pending = nil
        return .route(notificationID: pending.notificationID)
    }
}
