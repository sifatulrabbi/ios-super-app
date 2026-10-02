import UIKit

/// Closes everything presented above the app's screens: alerts, sheets, confirmation dialogs, share sheets. A lock calls
/// it so nothing the workspace presented stays above the PIN gate, visible or tappable (ISA-32: a sign-out alert stayed
/// over the gate after a lock).
@MainActor protocol PresentationDismissing {
    func dismissAll()
}

@MainActor struct NoPresentationDismissal: PresentationDismissing {
    func dismissAll() {}
}

/// Dismisses the presented chain of every window's root view controller, without animation, so it's gone in the same
/// update that shows the gate. Dismissing from the root closes the whole chain, however deep.
@MainActor struct UIKitPresentationDismissal: PresentationDismissing {
    func dismissAll() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for root in windows.compactMap(\.rootViewController) where root.presentedViewController != nil {
            root.dismiss(animated: false)
        }
    }
}
