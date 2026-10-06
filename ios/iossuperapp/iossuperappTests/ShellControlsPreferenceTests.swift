import Testing
import SwiftUI
import UIKit
import ModuleKit
import ModuleHost

/// ISA-86: the modifiers reach the shell through SwiftUI's preferences, in a real hosting view. A parent's buttons and a
/// child's Back combine, and a view that leaves takes its controls with it.
@MainActor struct ShellControlsPreferenceTests {
    @MainActor @Observable final class Probe {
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

    private func show(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    @Test(.timeLimit(.minutes(1))) func aParentsButtonsAndAChildsBackReachTheShellAndLeaveWithTheirView() async throws {
        let probe = Probe()
        let window = show(Reader(probe: probe))
        defer { window.isHidden = true }

        await waitUntilObserved { probe.controls.back != nil }
        #expect(probe.controls.buttons.map(\.id) == ["new"])
        #expect(probe.controls.back?.isEnabled == true)

        probe.showsChild = false
        await waitUntilObserved { probe.controls.back == nil }
        #expect(probe.controls.buttons.map(\.id) == ["new"], "The parent's buttons stay")
    }

    // MARK: Two screens in turn (ISA-86 review)

    @MainActor @Observable final class Shell {
        var screen = "A"
        /// What the stack reported, as ShellView keeps it.
        var reported = ShellControls()
        var calls: [String] = []
        /// What the bar and Back use, as ShellView reads it.
        var current: ShellControls { reported.from(screen) }
    }

    /// One screen with a New button and Back that look the same on every screen but record the screen's name.
    struct NamedScreen: View {
        let name: String
        let shell: Shell

        var body: some View {
            Text(name)
                .shellBarButtons([ShellBarButton(id: "new", systemImage: "plus", label: "New") { shell.calls.append(name) }])
                .shellBack(canGoBack: true) { shell.calls.append("back \(name)") }
        }
    }

    /// ShellView's arrangement: each screen tagged with its key, the whole stack read once, and a change slides.
    struct Slider: View {
        let shell: Shell

        var body: some View {
            ZStack {
                NamedScreen(name: shell.screen, shell: shell)
                    .shellControlsOwner(shell.screen)
                    .id(shell.screen)
                    .transition(.move(edge: .trailing))
            }
            .animation(.easeOut(duration: 0.2), value: shell.screen)
            .onPreferenceChange(ShellControlsKey.self) { value in
                MainActor.assumeIsolated { shell.reported = value }
            }
        }
    }

    /// Both screens are on screen during the slide and their controls look equal; the bar and Back must use the new
    /// screen's, and nothing of the old screen's while the new one hasn't reported yet.
    @Test(.timeLimit(.minutes(1))) func afterASlideTheNewScreensSameLookingControlsRunTheirOwnActions() async throws {
        let shell = Shell()
        let window = show(Slider(shell: shell))
        defer { window.isHidden = true }
        await waitUntilObserved { !shell.current.buttons.isEmpty }

        shell.screen = "B"
        #expect(shell.current.buttons.isEmpty, "Nothing of A's while B hasn't reported")
        await waitUntilObserved { !shell.current.buttons.isEmpty }
        let shown = shell.current
        shown.buttons[0].action()
        shown.back?.perform()

        #expect(shell.calls == ["B", "back B"])
    }

    // MARK: One screen whose sub-screen changes

    @MainActor @Observable final class NotesLike {
        var editing = true
        var reported = ShellControls()
        /// The button IDs the bar last drew.
        var drawn: [String] = []
        var current: ShellControls { reported.from("notes") }
    }

    /// Stands in for the shell's bar: it draws what it is given and records it.
    struct BarLike: View {
        let ids: [String]
        let model: NotesLike

        var body: some View {
            Text(ids.joined(separator: ","))
                .onChange(of: ids, initial: true) { _, now in model.drawn = now }
        }
    }

    /// Like Notes: one screen (one key) that shows an editor with two buttons and Back, or a list with one button,
    /// chosen by its model, with tasks on the group as NotesView has.
    struct NotesLikeScreen: View {
        let model: NotesLike

        var body: some View {
            Group {
                if model.editing {
                    Text("editor")
                        .shellBarButtons([
                            ShellBarButton(id: "new", systemImage: "plus", label: "New") {},
                            ShellBarButton(id: "delete", systemImage: "trash", label: "Delete") {},
                        ])
                        .shellBack(canGoBack: true) {}
                } else {
                    List { Text("row") }
                        .shellBarButtons([ShellBarButton(id: "new", systemImage: "plus", label: "New") {}])
                }
            }
            .task(id: model.editing) {}
        }
    }

    /// ShellView's arrangement around it, with the key that never changes while the editor turns into the list.
    struct OneKeyShell: View {
        let model: NotesLike

        var body: some View {
            VStack(spacing: 0) {
                ZStack {
                    AnyView(NotesLikeScreen(model: model))
                        .shellControlsOwner("notes")
                        .id("notes")
                        .transition(.move(edge: .trailing))
                }
                .animation(.easeOut(duration: 0.2), value: "notes")
                .onPreferenceChange(ShellControlsKey.self) { value in
                    MainActor.assumeIsolated { model.reported = value }
                }
                BarLike(ids: model.current.visibleButtons.map(\.id), model: model)
            }
        }
    }

    /// Within one screen key (Notes' editor turning into its list) the bar follows the screen's changed controls. The
    /// real case, Back from Notes' editor leaving Delete in the bar, is covered by
    /// `testNotesBarButtonsFollowItsScreenAndBackLeavesTheEditor`; this simpler arrangement never showed that bug.
    @Test(.timeLimit(.minutes(1))) func theBarFollowsAScreensChangedControlsUnderTheSameKey() async throws {
        let model = NotesLike()
        let window = show(OneKeyShell(model: model))
        defer { window.isHidden = true }
        #expect(await waitUntilObserved(within: .seconds(5)) { model.drawn == ["new", "delete"] }, "The bar draws the editor's buttons: \(model.drawn)")

        model.editing = false

        #expect(await waitUntilObserved(within: .seconds(5)) { model.current.buttons.map(\.id) == ["new"] }, "The list's buttons arrive: \(model.current.buttons.map(\.id))")
        #expect(model.current.back == nil, "The list has no Back of its own")
        #expect(await waitUntilObserved(within: .seconds(5)) { model.drawn == ["new"] }, "The bar draws the list's buttons: \(model.drawn)")
    }
}
