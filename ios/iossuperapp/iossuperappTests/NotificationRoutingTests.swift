import Testing
import ModuleHost
@testable import iossuperapp

/// A tapped iOS notification waits until Home for its own account takes it, once.
@MainActor struct NotificationRoutingTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let otherWorkspaceID = "01BX5ZZKBKACTAV9WEVGEMMVRZ"
    static let notificationID = "01J00000000000000000000001"

    @Test func onlyTheShellsOwnIdentifiersAreAccepted() {
        #expect(PendingNotification(userInfo: ["workspaceID": Self.workspaceID, "notificationID": Self.notificationID]) == PendingNotification(workspaceID: Self.workspaceID, notificationID: Self.notificationID))
        #expect(PendingNotification(userInfo: ["workspaceID": Self.workspaceID]) == nil)
        #expect(PendingNotification(userInfo: ["workspaceID": "../etc", "notificationID": Self.notificationID]) == nil)
        #expect(PendingNotification(userInfo: ["workspaceID": Self.workspaceID, "notificationID": 7]) == nil)
        #expect(PendingNotification(userInfo: [:]) == nil)
    }

    @Test func homeOfTheSameAccountRoutesItOnce() {
        let routes = PendingNotificationRoute()
        routes.hold(PendingNotification(workspaceID: Self.workspaceID, notificationID: Self.notificationID))

        #expect(routes.take(forHomeOf: Self.workspaceID) == .route(notificationID: Self.notificationID))
        #expect(routes.take(forHomeOf: Self.workspaceID) == .none, "A tap routes once")
    }

    @Test func homeOfAnotherAccountLeavesItHeldForItsOwnAccount() {
        let routes = PendingNotificationRoute()
        routes.hold(PendingNotification(workspaceID: Self.otherWorkspaceID, notificationID: Self.notificationID))

        #expect(routes.take(forHomeOf: Self.workspaceID) == .otherAccount)
        #expect(routes.take(forHomeOf: Self.otherWorkspaceID) == .route(notificationID: Self.notificationID), "It routes once its own account unlocks")
    }

    /// From the ISA-26 review: the shell writes and reads the tap's identifiers in two places; this pins them together.
    @Test func whatTheShellPutsInAnIOSRequestIsWhatATapReadsBack() {
        let userInfo = SystemNotificationRequest.userInfo(workspaceID: Self.workspaceID, notificationID: Self.notificationID)
        #expect(PendingNotification(userInfo: userInfo) == PendingNotification(workspaceID: Self.workspaceID, notificationID: Self.notificationID))
    }

    @Test func untilHomeTakesItTheTapWaits() {
        let routes = PendingNotificationRoute()
        routes.hold(PendingNotification(workspaceID: Self.workspaceID, notificationID: Self.notificationID))
        // Locked, signing in, starting the workspace: nothing takes it, so it is still there for Home.
        #expect(routes.pending != nil)
    }

    @Test func aNewerTapReplacesAnOlderOneStillWaiting() {
        let routes = PendingNotificationRoute()
        routes.hold(PendingNotification(workspaceID: Self.workspaceID, notificationID: Self.notificationID))
        routes.hold(PendingNotification(workspaceID: Self.workspaceID, notificationID: "01J00000000000000000000002"))

        #expect(routes.take(forHomeOf: Self.workspaceID) == .route(notificationID: "01J00000000000000000000002"))
    }
}
