import Foundation
import Observation

/// A notification the user tapped in iOS, held until the shell is unlocked on its account.
nonisolated struct PendingNotification: Equatable, Sendable {
    let workspaceID: String
    let notificationID: String

    /// Reads the identifiers the shell put in the iOS request. Anything else (or a malformed ID) is ignored.
    init?(userInfo: [AnyHashable: Any]) {
        guard let workspaceID = userInfo["workspaceID"] as? String, let notificationID = userInfo["notificationID"] as? String,
              ULID.isCanonical(workspaceID), ULID.isCanonical(notificationID) else { return nil }
        self.init(workspaceID: workspaceID, notificationID: notificationID)
    }

    init(workspaceID: String, notificationID: String) {
        self.workspaceID = workspaceID
        self.notificationID = notificationID
    }
}

/// Where a tapped notification waits. Only Home takes it, and Home exists only after the PIN, so routing always comes after
/// unlocking. A tap made while locked, or before launch finished, waits here until then.
@MainActor @Observable final class PendingNotificationRoute {
    static let shared = PendingNotificationRoute()

    enum Decision: Equatable {
        case none
        case route(notificationID: String)
        /// The notification belongs to another account on this iPhone; the open account's Home doesn't show it.
        case otherAccount
    }

    private(set) var pending: PendingNotification?

    func hold(_ notification: PendingNotification) { pending = notification }

    /// Called by Home for the unlocked workspace. Takes the pending notification once, whatever the decision.
    func take(forHomeOf workspaceID: String) -> Decision {
        guard let pending else { return .none }
        self.pending = nil
        return pending.workspaceID == workspaceID ? .route(notificationID: pending.notificationID) : .otherAccount
    }
}
