import Testing
import ModuleKit
import ModuleHost

/// ISA-86 review: during the 0.2 s slide between two screens both are on screen and both hand the bar their controls, so
/// the bar must use only the screen on show. Equality ignores actions, so a new screen whose buttons look the same as the
/// old screen's must still count as a change, or its own actions would never reach the bar.
@MainActor struct ShellControlsOwnerTests {
    final class Calls {
        var made: [String] = []
    }

    private func controls(_ name: String, calls: Calls, owner: String? = nil) -> ShellControls {
        var value = ShellControls()
        value.buttons = [ShellBarButton(id: "new", systemImage: "plus", label: "New") { calls.made.append(name) }]
        value.back = ShellNavigationHandler(isEnabled: true) { calls.made.append("back \(name)") }
        value.owner = owner.map(AnyHashable.init)
        return value
    }

    @Test func sameLookingControlsFromAnotherScreenAreAChange() {
        let calls = Calls()
        #expect(controls("A", calls: calls) == controls("B", calls: calls), "Without owners, actions don't count")
        #expect(controls("A", calls: calls, owner: "A") != controls("B", calls: calls, owner: "B"))
    }

    @Test func theBarUsesOnlyTheScreenOnShow() throws {
        let calls = Calls()
        let reported = controls("B", calls: calls, owner: "B")

        let shown = reported.from("B")
        try #require(shown.buttons.count == 1)
        shown.buttons[0].action()
        shown.back?.perform()

        #expect(calls.made == ["B", "back B"])
        #expect(reported.from("A").buttons.isEmpty, "Never another screen's buttons")
        #expect(reported.from("A").back == nil, "Never another screen's Back")
    }

    /// While one screen slides out and another in, the stack's value combines both screens; one screen's value replaces
    /// the other's whole, so Back and buttons never come from two screens at once.
    @Test func twoScreensOnShowTogetherNeverMix() {
        let calls = Calls()
        var combined = controls("A", calls: calls, owner: "A")
        var arriving = ShellControls()
        arriving.buttons = [ShellBarButton(id: "only", systemImage: "star", label: "Only") {}]
        arriving.owner = AnyHashable("B")

        combined.merge(arriving)

        #expect(combined.owner == AnyHashable("B"))
        #expect(combined.buttons.map(\.id) == ["only"])
        #expect(combined.back == nil, "A's Back doesn't stay with B's buttons")
    }

    @Test func withinOneScreenAParentsButtonsAndAChildsBackStillCombine() {
        var parent = ShellControls()
        parent.buttons = [ShellBarButton(id: "new", systemImage: "plus", label: "New") {}]
        var child = ShellControls()
        child.back = ShellNavigationHandler(isEnabled: true) {}

        parent.merge(child)

        #expect(parent.buttons.map(\.id) == ["new"])
        #expect(parent.back != nil)
    }
}
