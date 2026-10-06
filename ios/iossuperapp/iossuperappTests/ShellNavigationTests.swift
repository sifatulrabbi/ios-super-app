import Testing
import ModuleKit
@testable import iossuperapp

/// ISA-86: the shell's one Back chain, used by the navigation bar's Back and the left-edge swipe. Inside the open module
/// first, then the module closes to Home; shell screens pop one at a time; on Home it does nothing.
@MainActor struct ShellNavigationTests {
    /// Stands in for the host's `closeScreen()`.
    final class ModuleScreen {
        var isOpen = false
        var closes = 0
        func close() {
            isOpen = false
            closes += 1
        }
    }

    private func back(_ navigation: ShellNavigation, _ module: ModuleScreen, moduleBack: ShellNavigationHandler? = nil) -> ShellNavigation.BackStep {
        navigation.back(moduleOpen: module.isOpen, moduleBack: moduleBack, closeModule: module.close)
    }

    @Test func shellScreensPopOneAtATimeThenHomeDoesNothing() {
        let navigation = ShellNavigation()
        let module = ModuleScreen()
        navigation.push(.settings)
        navigation.push(.permissions)
        #expect(navigation.top == .permissions)

        #expect(back(navigation, module) == .popped)
        #expect(navigation.top == .settings)
        #expect(back(navigation, module) == .popped)
        #expect(navigation.top == nil, "Home")
        #expect(!navigation.canGoBack(moduleOpen: false), "Back is dimmed on Home")
        #expect(back(navigation, module) == .none)
        #expect(navigation.stack.isEmpty)
        #expect(module.closes == 0)
    }

    @Test func recentsGoesBackToHome() {
        let navigation = ShellNavigation()
        navigation.showRecents()
        #expect(navigation.top == .recents)
        #expect(navigation.canGoBack(moduleOpen: false))

        #expect(back(navigation, ModuleScreen()) == .popped)
        #expect(navigation.top == nil)
    }

    /// A module that can go back does so and stays open; the shell doesn't touch its own stack.
    @Test func aModuleThatCanGoBackGoesBackInside() {
        let navigation = ShellNavigation()
        let module = ModuleScreen()
        module.isOpen = true
        var movedInside = 0
        let handler = ShellNavigationHandler(isEnabled: true) { movedInside += 1 }

        #expect(back(navigation, module, moduleBack: handler) == .insideModule)
        #expect(movedInside == 1)
        #expect(module.isOpen)
        #expect(module.closes == 0)
    }

    /// At the module's root (no handler, or one that can't go back), Back closes the module, which shows Home.
    @Test func aModuleAtItsRootClosesToHome() {
        let navigation = ShellNavigation()
        let module = ModuleScreen()
        module.isOpen = true
        var movedInside = 0
        let atRoot = ShellNavigationHandler(isEnabled: false) { movedInside += 1 }
        #expect(navigation.canGoBack(moduleOpen: true))

        #expect(back(navigation, module, moduleBack: atRoot) == .closedModule)
        #expect(movedInside == 0)
        #expect(!module.isOpen)

        module.isOpen = true
        #expect(back(navigation, module) == .closedModule, "No handler at all")
        #expect(module.closes == 2)
    }

    /// Opening a module (from Recents or a notification) empties the stack, so the module's Back ends on Home.
    @Test func openingAModuleEmptiesTheStack() {
        let navigation = ShellNavigation()
        navigation.showRecents()
        navigation.push(.settings)

        #expect(navigation.showOpenedModule(isHome: true))
        #expect(navigation.stack.isEmpty)
    }

    @Test func homeEmptiesTheStackAndRecentsReplacesIt() {
        let navigation = ShellNavigation()
        navigation.push(.settings)
        navigation.push(.permissions)
        navigation.showRecents()
        #expect(navigation.stack == [.recents])
        navigation.goHome()
        #expect(navigation.stack.isEmpty)
    }

    /// The slide's direction follows the last move.
    @Test func theLastMoveSaysWhichWayToSlide() {
        let navigation = ShellNavigation()
        let module = ModuleScreen()
        navigation.push(.settings)
        #expect(navigation.lastMove == .forward)
        _ = back(navigation, module)
        #expect(navigation.lastMove == .back)
        navigation.showRecents()
        #expect(navigation.lastMove == .forward)
        navigation.goHome()
        #expect(navigation.lastMove == .back)
    }
}
