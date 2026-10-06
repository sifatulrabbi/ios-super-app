import Testing
@testable import ModuleKit

/// ISA-86: what a screen hands the shell's navigation bar. The modifiers only set fields of `ShellControls`; these tests
/// cover how the fields combine and what the bar shows. The SwiftUI wiring itself is proven in the app's tests.
@MainActor struct ShellControlsTests {
    private func button(_ id: String, enabled: Bool = true, count: Int? = nil, action: @escaping @MainActor () -> Void = {}) -> ShellBarButton {
        ShellBarButton(id: id, systemImage: "circle", label: id, isEnabled: enabled, count: count, action: action)
    }

    @Test func nothingSetIsEmpty() {
        let controls = ShellControls()
        #expect(controls.buttons.isEmpty)
        #expect(controls.back == nil)
        #expect(controls.forward == nil)
    }

    /// A parent's buttons and a child's Back come from different views; merging keeps both.
    @Test func fieldsSetByDifferentViewsCombine() {
        var parent = ShellControls()
        parent.buttons = [button("new")]
        var child = ShellControls()
        child.back = ShellNavigationHandler(isEnabled: true) {}

        var merged = ShellControls()
        merged.merge(child)
        merged.merge(parent)

        #expect(merged.buttons.map(\.id) == ["new"])
        #expect(merged.back?.isEnabled == true)
        #expect(merged.forward == nil)
    }

    /// A field the later value leaves unset doesn't wipe one an earlier value set.
    @Test func anUnsetFieldDoesNotClearASetOne() {
        var merged = ShellControls()
        var first = ShellControls()
        first.buttons = [button("a")]
        first.forward = ShellNavigationHandler(isEnabled: false) {}
        merged.merge(first)
        merged.merge(ShellControls())

        #expect(merged.buttons.map(\.id) == ["a"])
        #expect(merged.forward?.isEnabled == false)
    }

    @Test func theLaterSetFieldWins() {
        var merged = ShellControls()
        var first = ShellControls()
        first.buttons = [button("a")]
        var second = ShellControls()
        second.buttons = [button("b"), button("c")]
        merged.merge(first)
        merged.merge(second)

        #expect(merged.buttons.map(\.id) == ["b", "c"])
    }

    /// The bar has room for four module buttons; a fifth is never shown.
    @Test func theBarShowsAtMostFourButtons() {
        var controls = ShellControls()
        controls.buttons = (1...6).map { button("b\($0)") }

        #expect(controls.visibleButtons.map(\.id) == ["b1", "b2", "b3", "b4"])
        #expect(ShellControls.maxButtons == 4)
    }

    /// Closures can't be compared, so equality ignores the action (see `ShellBarButton`); everything the bar draws counts.
    @Test func equalityIgnoresTheActionButSeesWhatTheBarDraws() {
        #expect(button("a", action: {}) == button("a", action: { print("other") }))
        #expect(button("a") != button("a", enabled: false))
        #expect(button("a") != button("a", count: 3))
        #expect(button("a") != button("b"))
        #expect(ShellNavigationHandler(isEnabled: true) {} == ShellNavigationHandler(isEnabled: true) { print("other") })
        #expect(ShellNavigationHandler(isEnabled: true) {} != ShellNavigationHandler(isEnabled: false) {})
    }

    /// The bar runs a handler only when it is enabled.
    @Test func aDisabledHandlerDoesNothing() {
        var ran = 0
        let off = ShellNavigationHandler(isEnabled: false) { ran += 1 }
        let on = ShellNavigationHandler(isEnabled: true) { ran += 1 }

        #expect(!off.performIfEnabled())
        #expect(on.performIfEnabled())
        #expect(ran == 1)
    }
}
