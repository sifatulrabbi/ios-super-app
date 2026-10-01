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

    @Test func everyStatusHasAPlainLabel() {
        #expect(PermissionsView.label(.granted) == "Allowed")
        #expect(PermissionsView.label(.denied) == "Not allowed")
        #expect(PermissionsView.label(.notDetermined) == "Not asked yet")
        #expect(SystemPermission.allCases.map(PermissionsView.name(of:)) == ["Notifications"])
    }
}
