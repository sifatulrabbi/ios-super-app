import Testing
import UIKit
@testable import iossuperapp

/// ISA-86: the edge swipe refuses a touch while anything is presented over the shell (a sheet, an alert), so Back never
/// moves the screen underneath it. Found: the recognizers sit on the window itself, and the guard looked for the window
/// with `view.window`, which is nil for a window, so it never saw anything presented and let every swipe through.
@MainActor struct EdgeSwipeGuardTests {
    @Test(.timeLimit(.minutes(1))) func theGuardFindsTheWindowItIsAttachedTo() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // The way the app installs them: the installer view joins the window and puts its recognizers on it.
        root.view.addSubview(EdgeSwipeInstaller.InstallerView())
        let recognizers = (window.gestureRecognizers ?? []).compactMap { $0 as? UIScreenEdgePanGestureRecognizer }
        #expect(recognizers.count == 2, "One for each side edge, on the window")
        let swipe = try #require(recognizers.first)
        let rules = try #require(swipe.delegate)
        #expect(swipe.view === window)

        #expect(rules.gestureRecognizer?(swipe, shouldReceive: UITouch()) == true, "Nothing presented: the swipe may start")

        let sheet = UIViewController()
        await withCheckedContinuation { done in root.present(sheet, animated: false) { done.resume() } }
        #expect(rules.gestureRecognizer?(swipe, shouldReceive: UITouch()) == false, "A sheet is presented: the swipe is refused")

        await withCheckedContinuation { done in sheet.dismiss(animated: false) { done.resume() } }
        #expect(rules.gestureRecognizer?(swipe, shouldReceive: UITouch()) == true, "The sheet closed: the swipe may start again")
    }

    /// Another pan (a scroll view, a list row's swipe action) waits for an edge swipe to fail, so a swipe from the edge
    /// is Back rather than a scroll; a tap never waits, and neither does the other edge's swipe.
    @Test func otherPansWaitForTheEdgeSwipeButTapsDoNot() throws {
        let rules = EdgeSwipeInstaller.Rules()
        let swipe = UIScreenEdgePanGestureRecognizer()
        swipe.delegate = rules

        #expect(rules.gestureRecognizer(swipe, shouldBeRequiredToFailBy: UIPanGestureRecognizer()))
        #expect(!rules.gestureRecognizer(swipe, shouldBeRequiredToFailBy: UITapGestureRecognizer()))
        #expect(!rules.gestureRecognizer(swipe, shouldBeRequiredToFailBy: UIScreenEdgePanGestureRecognizer()))
    }
}
