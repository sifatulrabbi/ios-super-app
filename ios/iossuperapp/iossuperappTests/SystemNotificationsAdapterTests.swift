import Testing
import UserNotifications
import ModuleKit
@testable import iossuperapp

/// How iOS's answers map onto the shell's permission states and labels.
struct SystemNotificationsAdapterTests {
    @Test(arguments: [
        (UNAuthorizationStatus.authorized, PermissionStatus.granted),
        (.provisional, .granted),
        (.ephemeral, .granted),
        (.denied, .denied),
        (.notDetermined, .notDetermined),
    ])
    func iOSAuthorizationMapsToTheShellsStatus(_ authorization: UNAuthorizationStatus, _ expected: PermissionStatus) {
        #expect(UserNotificationsAdapter.status(of: authorization) == expected)
    }

    /// Found in the ISA-25 review: a banner over the PIN screen would show a module's title and body before unlocking.
    @Test func noBannerWhileLockedButTheAlertStillGoesToTheList() {
        #expect(NotificationPresenter.options(unlocked: false) == [.list])
        #expect(NotificationPresenter.options(unlocked: true) == [.banner, .list])
    }

    @MainActor @Test func thePresenterStartsLockedAndFollowsTheShell() {
        let presenter = NotificationPresenter(routes: PendingNotificationRoute())
        #expect(presenter.isUnlocked == false, "Locked until the shell says Home is showing")
        presenter.setUnlocked(true)
        #expect(presenter.isUnlocked)
        presenter.setUnlocked(false)
        #expect(presenter.isUnlocked == false)
    }

    @Test func everyStatusHasAPlainLabel() {
        #expect(PermissionsView.label(.granted) == "Allowed")
        #expect(PermissionsView.label(.denied) == "Not allowed")
        #expect(PermissionsView.label(.notDetermined) == "Not asked yet")
        #expect(SystemPermission.allCases.map(PermissionsView.name(of:)) == ["Notifications"])
    }
}
