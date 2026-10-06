import Testing
import UIKit
@testable import iossuperapp

/// Where the WorkOS sign-in sheet shows. With no window scene at all, there is nowhere to show it, so sign-in fails
/// instead of the app crashing (ISA-86 review).
@MainActor struct SignInAnchorTests {
    @Test func noSceneMeansNoAnchor() {
        #expect(WorkOSAuthProvider.anchor(in: []) == nil)
    }

    @Test func theAppsSceneGivesAnAnchor() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        #expect(WorkOSAuthProvider.anchor(in: scenes) != nil)
    }
}
