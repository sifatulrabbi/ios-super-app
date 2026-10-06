import Observation
import ModuleKit

/// A shell screen. Home is no screen: it is what shows when the stack is empty. A plain value, so `nonisolated`.
nonisolated enum ShellScreen: Hashable, Sendable {
    case settings
    case permissions
    case notifications
    case recents
    /// Reached from an unhealthy module's tile, scrolled to that module.
    case diagnostics(focus: ModuleID?)
    case moduleSettings(ModuleID)
}

/// The shell's navigation: a stack of shell screens over Home (ISA-86). The open module's screen is the host's and shows
/// over everything; opening one empties the stack, so its Back ends on Home. A lock takes ShellView off screen; keeping
/// this outside the view lets the unlock come back to where the user was, sub-screens included (V1 spec).
@MainActor @Observable final class ShellNavigation {
    enum Move { case forward, back }

    /// What one Back did.
    enum BackStep: Equatable {
        /// The open module went back inside itself.
        case insideModule
        /// The open module was at its root, so its screen closed and Home shows.
        case closedModule
        /// A shell screen closed.
        case popped
        /// Home: nothing to go back to.
        case none
    }

    private(set) var stack: [ShellScreen] = []
    /// Which way the last change went, so the screen slides the right way.
    private(set) var lastMove = Move.forward
    /// Whether the navigation bar is shrunk to its one round button. Kept here, so a lock keeps it; a new launch starts
    /// with the full bar (Sifatul's choice).
    var isBarCollapsed = false

    /// The shell screen showing when no module is open; nil is Home.
    var top: ShellScreen? { stack.last }

    func push(_ screen: ShellScreen) {
        lastMove = .forward
        stack.append(screen)
    }

    /// Home, with nothing open over it.
    func goHome() {
        lastMove = .back
        stack = []
    }

    /// Recents replaces whatever shell screens were open.
    func showRecents() {
        lastMove = .forward
        stack = [.recents]
    }

    /// Whether Back can do anything: false only on Home with no module open, where the bar's Back is dimmed.
    func canGoBack(moduleOpen: Bool) -> Bool { moduleOpen || !stack.isEmpty }

    /// The one Back: the bar's button and the left-edge swipe both call it. Inside the open module first (when its handler
    /// can go back), else the module's screen closes to Home, else the top shell screen closes, else nothing.
    @discardableResult
    func back(moduleOpen: Bool, moduleBack: ShellNavigationHandler?, closeModule: () -> Void) -> BackStep {
        if moduleOpen {
            if moduleBack?.performIfEnabled() == true { return .insideModule }
            lastMove = .back
            closeModule()
            return .closedModule
        }
        guard !stack.isEmpty else { return .none }
        lastMove = .back
        stack.removeLast()
        return .popped
    }

    /// Shows the module a route or a Recents row just opened. These arrive late, and a lock in between keeps the
    /// workspace (the host still opens the module, seen after unlock), so navigation moves only while Home shows.
    /// Returns whether it moved.
    @discardableResult
    func showOpenedModule(isHome: Bool) -> Bool {
        guard isHome else { return false }
        lastMove = .forward
        stack = []
        return true
    }

    /// Shows the Notification Center, under the same rule as `showOpenedModule`.
    @discardableResult
    func showNotifications(isHome: Bool) -> Bool {
        guard isHome else { return false }
        lastMove = .forward
        stack = [.notifications]
        return true
    }
}

/// Hands out one `ShellNavigation` per run of a workspace: the same one across locks, a fresh one after signing out
/// and in again or for another account. Not observable on purpose: ContentView asks for it while drawing.
@MainActor final class ShellNavigationStore {
    private var current: (run: RootCoordinator.RunningWorkspace?, navigation: ShellNavigation)?

    func navigation(for run: RootCoordinator.RunningWorkspace?) -> ShellNavigation {
        if let current, current.run == run { return current.navigation }
        let navigation = ShellNavigation()
        current = (run, navigation)
        return navigation
    }
}
