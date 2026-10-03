import Foundation
import Testing
import UIKit
@testable import iossuperapp

/// ISA-70: the shell bar sat on top of the software keyboard and covered the line being typed in Notes. It now steps
/// aside for a software keyboard, but not for a hardware keyboard's shortcut bar, which would take Home and Recents away.
struct ShellKeyboardTests {
    /// The iPhone 17 Pro Max, in points.
    static let screen = CGRect(x: 0, y: 0, width: 440, height: 956)
    /// As measured on the simulator: the software keyboard with its suggestions row.
    static let softwareKeyboard = CGRect(x: 0, y: 609, width: 440, height: 347)
    /// A hardware keyboard's shortcut bar.
    static let shortcutBar = CGRect(x: 0, y: 887, width: 440, height: 69)
    /// Where the software keyboard sits while a hardware keyboard is connected (seen in `xcodebuild test` runs).
    static let offScreen = CGRect(x: 0, y: 1000, width: 440, height: 245)

    @Test func aSoftwareKeyboardHidesTheBar() {
        #expect(ShellKeyboard.hidesShellBar(keyboardEndFrame: Self.softwareKeyboard, screen: Self.screen))
    }

    @Test func aHardwareKeyboardsShortcutBarKeepsTheBar() {
        #expect(!ShellKeyboard.hidesShellBar(keyboardEndFrame: Self.shortcutBar, screen: Self.screen))
    }

    @Test func aKeyboardEndingOffScreenKeepsTheBar() {
        #expect(!ShellKeyboard.hidesShellBar(keyboardEndFrame: Self.offScreen, screen: Self.screen))
    }

    @Test func onlyThePartOnScreenCounts() {
        // Mostly below the screen's edge, as during a slide-out: only 100 points still show.
        #expect(!ShellKeyboard.hidesShellBar(keyboardEndFrame: CGRect(x: 0, y: 856, width: 440, height: 347), screen: Self.screen))
        #expect(ShellKeyboard.hidesShellBar(keyboardEndFrame: CGRect(x: 0, y: 806, width: 440, height: 347), screen: Self.screen))
    }
}

/// A keyboard the test moves by hand.
@MainActor final class FakeKeyboardEvents: KeyboardEventSource {
    private let stream: AsyncStream<KeyboardEvent>
    private let continuation: AsyncStream<KeyboardEvent>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    func events() -> AsyncStream<KeyboardEvent> { stream }
    func send(_ event: KeyboardEvent) { continuation.yield(event) }
    func finish() { continuation.finish() }
}

/// The bar's state following a keyboard source, the way `ShellView` runs it (`.task { await bar.follow(source) }`), so
/// the software-keyboard path is covered without a simulator whose hardware keyboard keeps the real one off screen.
@MainActor struct ShellBarStateTests {
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    @Test(.timeLimit(.minutes(1))) func aSoftwareKeyboardHidesTheBarAndPuttingItAwayBringsItBack() async {
        let keyboard = FakeKeyboardEvents()
        let bar = ShellBarState()
        let following = Task { await bar.follow(keyboard) }
        #expect(bar.barShows(fullScreen: false))

        keyboard.send(.willMove(frame: ShellKeyboardTests.softwareKeyboard, screen: ShellKeyboardTests.screen))
        #expect(await waitUntil { !bar.barShows(fullScreen: false) }, "The bar steps aside for the keyboard")

        keyboard.send(.willHide)
        #expect(await waitUntil { bar.barShows(fullScreen: false) }, "Putting the keyboard away brings it back")

        keyboard.finish()
        await following.value
    }

    @Test(.timeLimit(.minutes(1))) func aKeyboardSlidingOffScreenBringsTheBarBack() async {
        let keyboard = FakeKeyboardEvents()
        let bar = ShellBarState()
        let following = Task { await bar.follow(keyboard) }

        keyboard.send(.willMove(frame: ShellKeyboardTests.softwareKeyboard, screen: ShellKeyboardTests.screen))
        #expect(await waitUntil { bar.keyboardCoversBar })
        keyboard.send(.willMove(frame: ShellKeyboardTests.offScreen, screen: ShellKeyboardTests.screen))
        #expect(await waitUntil { !bar.keyboardCoversBar })

        keyboard.finish()
        await following.value
    }

    @Test func aHardwareKeyboardKeepsTheBarAndFullScreenAlwaysHidesIt() {
        let bar = ShellBarState()
        bar.handle(.willMove(frame: ShellKeyboardTests.shortcutBar, screen: ShellKeyboardTests.screen))
        #expect(bar.barShows(fullScreen: false))
        #expect(!bar.barShows(fullScreen: true))
    }

    /// Cancelling the follower (the view went away) ends it, and it removes its observers.
    @Test(.timeLimit(.minutes(1))) func followingEndsWhenItsTaskIsCancelled() async {
        let bar = ShellBarState()
        let following = Task { await bar.follow(LiveKeyboardEvents()) }
        following.cancel()
        await following.value
    }

    /// The live adapter turns UIKit's notifications into events: a frame with its screen, and a hide.
    @Test(.timeLimit(.minutes(1))) func theLiveAdapterReadsUIKitsKeyboardNotifications() async {
        let bar = ShellBarState()
        let following = Task { await bar.follow(LiveKeyboardEvents()) }
        // The stream's observers are added when the follower starts iterating; post until it has heard one.
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen.bounds }.first ?? ShellKeyboardTests.screen
        let covering = CGRect(x: 0, y: screen.maxY - 347, width: screen.width, height: 347)
        let heard = await waitUntil {
            NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [UIResponder.keyboardFrameEndUserInfoKey: covering])
            return bar.keyboardCoversBar
        }
        #expect(heard)

        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        #expect(await waitUntil { !bar.keyboardCoversBar })

        following.cancel()
        await following.value
    }
}
