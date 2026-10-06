import UIKit

/// A blank window over the whole app while its scene isn't active, so the iOS app switcher's card (live while the user
/// swipes up, then iOS's snapshot) shows nothing from the app (ISA-91). It goes up when a scene is about to stop being
/// active, which comes before the snapshot, and comes off as soon as the scene is active again.
///
/// A window of its own above alerts, not a SwiftUI overlay: an overlay on the root view stays under the sheets, alerts and
/// dialogs the app presented. It is only ever shown, never made key, so the keyboard focus underneath is kept.
@MainActor final class AppSwitcherCover {
    /// Above alerts, so it covers everything the app presented.
    static let windowLevel = UIWindow.Level.alert + 1

    private let center: NotificationCenter
    private var observers: [any NSObjectProtocol] = []
    /// One per scene that has stopped being active since it was last active.
    private(set) var coverWindows: [ObjectIdentifier: UIWindow] = [:]

    /// `notificationCenter` is where the scene notifications arrive; tests pass their own instead of the app's default.
    init(notificationCenter: NotificationCenter = .default) {
        center = notificationCenter
        // UIKit posts these on the main thread, before the scene's phase changes. Handled right there, not in a hop to
        // the main actor as `AppLifecycle` does: a hop would put the cover up after iOS may already have shown the card.
        observers = [
            notificationCenter.addObserver(forName: UIScene.willDeactivateNotification, object: nil, queue: nil) { [weak self] note in
                let scene = note.object as? UIWindowScene
                MainActor.assumeIsolated { if let scene { self?.cover(scene) } }
            },
            notificationCenter.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: nil) { [weak self] note in
                let scene = note.object as? UIScene
                MainActor.assumeIsolated { if let scene { self?.uncover(scene) } }
            },
        ]
    }

    isolated deinit {
        for observer in observers { center.removeObserver(observer) }
    }

    func cover(_ scene: UIWindowScene) {
        let window = coverWindows[ObjectIdentifier(scene)] ?? Self.makeWindow(on: scene)
        coverWindows[ObjectIdentifier(scene)] = window
        window.isHidden = false
    }

    /// Takes any scene: UIKit posts the activation with a `UIScene`, and one that was never covered has nothing to hide.
    func uncover(_ scene: UIScene) {
        coverWindows.removeValue(forKey: ObjectIdentifier(scene))?.isHidden = true
    }

    private static func makeWindow(on scene: UIWindowScene) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        window.windowLevel = windowLevel
        // The app is always dark (`preferredColorScheme(.dark)`), and this window isn't under SwiftUI's setting.
        window.overrideUserInterfaceStyle = .dark
        let blank = UIViewController()
        blank.view.backgroundColor = .systemBackground
        window.rootViewController = blank
        window.accessibilityElementsHidden = true
        return window
    }
}
