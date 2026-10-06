import Foundation
import Testing
import UIKit
@testable import iossuperapp

/// ISA-91: the blank window the iOS app switcher shows instead of the app. Runs on the test host's real scene, with the
/// scene notifications posted on a private notification center instead of the app's.
@MainActor struct AppSwitcherCoverTests {
    private let center = NotificationCenter()

    private func hostScene() throws -> UIWindowScene {
        try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }

    @Test func aSceneStoppingBeingActiveIsCoveredAboveEverythingUntilItIsActiveAgain() throws {
        let scene = try hostScene()
        let cover = AppSwitcherCover(notificationCenter: center)
        let keyWindow = scene.keyWindow

        center.post(name: UIScene.willDeactivateNotification, object: scene)

        let window = try #require(cover.coverWindows[ObjectIdentifier(scene)])
        #expect(!window.isHidden)
        #expect(window.windowScene === scene)
        #expect(window.windowLevel == AppSwitcherCover.windowLevel)
        #expect(window.windowLevel > .alert, "Above the alerts, sheets and dialogs the app presented")
        #expect(window.windowLevel > (keyWindow?.windowLevel ?? .normal), "Above the app's own window")
        #expect(window.frame == scene.effectiveGeometry.coordinateSpace.bounds, "The whole screen")
        #expect(scene.keyWindow === keyWindow, "Never made key, so the focus underneath stays")
        // Blank in the app's own dark look: this window isn't under SwiftUI's `preferredColorScheme(.dark)`.
        #expect(window.overrideUserInterfaceStyle == .dark)
        #expect(window.rootViewController?.view.backgroundColor == .systemBackground)
        #expect(window.rootViewController?.view.subviews.isEmpty == true, "Nothing drawn on it")

        center.post(name: UIScene.didActivateNotification, object: scene)

        #expect(window.isHidden)
        #expect(cover.coverWindows.isEmpty)
    }

    /// Going to the background deactivates first, so a second deactivation (no return in between) keeps the one cover.
    @Test func aRepeatedDeactivationKeepsOneCover() throws {
        let scene = try hostScene()
        let cover = AppSwitcherCover(notificationCenter: center)

        center.post(name: UIScene.willDeactivateNotification, object: scene)
        let first = try #require(cover.coverWindows[ObjectIdentifier(scene)])
        center.post(name: UIScene.willDeactivateNotification, object: scene)

        #expect(cover.coverWindows.count == 1)
        #expect(cover.coverWindows[ObjectIdentifier(scene)] === first)
        center.post(name: UIScene.didActivateNotification, object: scene)
        #expect(first.isHidden)
    }
}
