import SwiftUI
import UIKit

/// Swipes from the screen's side edges (ISA-86): from the left edge is the shell's Back, from the right edge is forward
/// in the open module. Only a finished swipe acts; there is no preview that follows the finger.
enum EdgeSwipe {
    enum Edge { case left, right }

    /// How far inward the finger must have moved, in points.
    static let minimumDistance: CGFloat = 60
    /// How fast an inward flick must be, in points per second, to count even when short.
    static let minimumFlickVelocity: CGFloat = 500

    /// Whether a swipe that ended with this movement and speed counts. Inward is +x from the left edge and -x from the
    /// right. A swipe flicked back toward its edge never counts, however far it went.
    static func completes(from edge: Edge, translationX: CGFloat, velocityX: CGFloat) -> Bool {
        let inward: CGFloat = edge == .left ? 1 : -1
        let distance = translationX * inward
        let velocity = velocityX * inward
        guard velocity > -minimumFlickVelocity else { return false }
        return distance >= minimumDistance || (distance > 0 && velocity >= minimumFlickVelocity)
    }
}

/// Puts two screen-edge recognizers on the window this view is in, and takes them off when it leaves (the PIN gate
/// replaces the shell, so the gate never has them). On the window, they see swipes over every screen, the web view too.
struct EdgeSwipeInstaller: UIViewRepresentable {
    let onSwipe: @MainActor (EdgeSwipe.Edge) -> Void

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.isUserInteractionEnabled = false
        view.onSwipe = onSwipe
        return view
    }

    func updateUIView(_ view: InstallerView, context: Context) {
        view.onSwipe = onSwipe
    }

    final class InstallerView: UIView {
        var onSwipe: (@MainActor (EdgeSwipe.Edge) -> Void)?
        private var recognizers: [UIScreenEdgePanGestureRecognizer] = []
        private let rules = Rules()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            for recognizer in recognizers { recognizer.view?.removeGestureRecognizer(recognizer) }
            recognizers = []
            guard let window else { return }
            for edges in [UIRectEdge.left, .right] {
                let recognizer = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(swiped(_:)))
                recognizer.edges = edges
                recognizer.delegate = rules
                window.addGestureRecognizer(recognizer)
                recognizers.append(recognizer)
            }
        }

        @objc private func swiped(_ recognizer: UIScreenEdgePanGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            let edge: EdgeSwipe.Edge = recognizer.edges.contains(.left) ? .left : .right
            guard EdgeSwipe.completes(from: edge, translationX: recognizer.translation(in: view).x, velocityX: recognizer.velocity(in: view).x) else { return }
            onSwipe?(edge)
        }
    }

    /// When the swipes may start, and how they share touches with everything else on screen.
    final class Rules: NSObject, UIGestureRecognizerDelegate {
        /// Refuses a swipe that starts while anything is presented over the shell (a sheet, an alert, a confirmation
        /// dialog, iOS 26's popover-style one included), so Back never moves the screen underneath it. iOS still closes a
        /// dialog on that touch, as on any touch outside it (`testAnEdgeSwipeDoesNothingWhileASheetShows`,
        /// `testAnEdgeSwipeDoesNothingWhileNotesDeleteConfirmationShows`). Decided when the finger lands, before iOS starts
        /// closing what was presented.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // The recognizers sit on the window itself, whose own `window` is nil (`theGuardFindsTheWindowItIsAttachedTo`).
            let window = gestureRecognizer.view as? UIWindow ?? gestureRecognizer.view?.window
            return !Self.presentsAnything(in: window)
        }

        static func presentsAnything(in window: UIWindow?) -> Bool {
            guard let root = window?.rootViewController else { return false }
            return presentsAnything(root)
        }

        /// Whether `controller` or any controller inside it (its children, all the way down) presents something.
        static func presentsAnything(_ controller: UIViewController) -> Bool {
            if controller.presentedViewController != nil { return true }
            return controller.children.contains { presentsAnything($0) }
        }

        /// Other pans (a scroll view, a list row's swipe action, a page's carousel) wait for a swipe that started at the
        /// edge to fail; taps never wait.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && !(other is UIScreenEdgePanGestureRecognizer)
        }
    }
}
