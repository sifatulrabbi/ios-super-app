import Testing
import SwiftUI
import UIKit
import ModuleKit

/// ISA-86: the modifiers reach the shell through SwiftUI's preferences, in a real hosting view. A parent's buttons and a
/// child's Back combine, and a view that leaves takes its controls with it.
@MainActor struct ShellControlsPreferenceTests {
    @Observable final class Probe {
        var controls = ShellControls()
        var showsChild = true
    }

    struct Screen: View {
        let probe: Probe

        var body: some View {
            VStack {
                if probe.showsChild {
                    Text("child").shellBack(canGoBack: true) {}
                }
            }
            .shellBarButtons([ShellBarButton(id: "new", systemImage: "plus", label: "New") {}])
        }
    }

    struct Reader: View {
        let probe: Probe

        var body: some View {
            Screen(probe: probe)
                .onPreferenceChange(ShellControlsKey.self) { value in
                    MainActor.assumeIsolated { probe.controls = value }
                }
        }
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test(.timeLimit(.minutes(1))) func aParentsButtonsAndAChildsBackReachTheShellAndLeaveWithTheirView() async throws {
        let probe = Probe()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: Reader(probe: probe))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        #expect(await waitUntil { probe.controls.back != nil }, "The child's Back arrived")
        #expect(probe.controls.buttons.map(\.id) == ["new"])
        #expect(probe.controls.back?.isEnabled == true)

        probe.showsChild = false
        #expect(await waitUntil { probe.controls.back == nil }, "The child left, so its Back did too")
        #expect(probe.controls.buttons.map(\.id) == ["new"], "The parent's buttons stay")
    }
}
