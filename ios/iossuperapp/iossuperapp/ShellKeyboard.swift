import SwiftUI
import UIKit

/// What the shell needs to hear about the keyboard.
enum KeyboardEvent: Equatable, Sendable {
    /// The keyboard is about to end at `frame`, on a screen with `screen` bounds (both in screen coordinates). A
    /// hardware keyboard's shortcut bar and a keyboard sliding off screen both arrive this way.
    case willMove(frame: CGRect, screen: CGRect)
    case willHide
}

/// The keyboard port: where keyboard events come from. `LiveKeyboardEvents` adapts UIKit's notifications; tests drive a
/// fake, so the software-keyboard path is covered even where the simulator has a hardware keyboard connected.
protocol KeyboardEventSource {
    /// A stream of events; finishing the consuming task ends it and stops listening.
    func events() -> AsyncStream<KeyboardEvent>
}

/// When the shell bar steps aside for the keyboard.
enum ShellKeyboard {
    /// The shortest keyboard that hides the bar. A hardware keyboard leaves only the shortcut bar (about 55 to 70 points)
    /// on screen; hiding the bar for that would take Home and Recents away for as long as a text field has focus.
    static let minimumCoveringHeight: CGFloat = 150

    /// Whether the keyboard, ending at `keyboardEndFrame` (screen coordinates), covers enough of the screen's bottom to
    /// hide the shell bar. An off-screen frame (the keyboard leaving) never does.
    static func hidesShellBar(keyboardEndFrame: CGRect, screen: CGRect) -> Bool {
        keyboardEndFrame.intersection(screen).height >= minimumCoveringHeight
    }
}

/// Whether the shell's navigation bar shows: always, except while a software keyboard covers the bottom of the screen.
/// No module can hide it (ISA-86). `ShellView` holds one and has it follow a `KeyboardEventSource`. Transient on purpose:
/// a lock dismisses the keyboard and builds the shell again.
@Observable final class ShellBarState {
    /// Whether a software keyboard covers the bottom of the screen now.
    private(set) var keyboardCoversBar = false

    var barShows: Bool { !keyboardCoversBar }

    func handle(_ event: KeyboardEvent) {
        switch event {
        case .willMove(let frame, let screen): keyboardCoversBar = ShellKeyboard.hidesShellBar(keyboardEndFrame: frame, screen: screen)
        case .willHide: keyboardCoversBar = false
        }
    }

    /// Handles every event until the source finishes or the calling task is cancelled (the view went away).
    func follow(_ source: any KeyboardEventSource) async {
        for await event in source.events() { handle(event) }
    }
}

/// The live adapter: UIKit's keyboard notifications, read on the main queue.
struct LiveKeyboardEvents: KeyboardEventSource {
    func events() -> AsyncStream<KeyboardEvent> {
        AsyncStream { continuation in
            let center = NotificationCenter.default
            let move = center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    if let event = Self.moveEvent(from: note) { continuation.yield(event) }
                }
            }
            let hide = center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in
                continuation.yield(.willHide)
            }
            let observers = Observers(center: center, tokens: [move, hide])
            continuation.onTermination = { _ in observers.remove() }
        }
    }

    /// The end frame and the screen it is on; nil when the notification carries no frame.
    static func moveEvent(from note: Notification) -> KeyboardEvent? {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let screen = (note.object as? UIScreen)?.bounds ?? UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.screen.bounds }).first
        else { return nil }
        return .willMove(frame: frame, screen: screen)
    }

    /// The observer tokens, removed once when the stream ends. `nonisolated`: the stream may end on any thread, and
    /// NotificationCenter removes observers safely from any thread.
    private nonisolated final class Observers: @unchecked Sendable {
        private let center: NotificationCenter
        private let tokens: [any NSObjectProtocol]
        init(center: NotificationCenter, tokens: [any NSObjectProtocol]) {
            self.center = center
            self.tokens = tokens
        }
        func remove() { for token in tokens { center.removeObserver(token) } }
    }
}
