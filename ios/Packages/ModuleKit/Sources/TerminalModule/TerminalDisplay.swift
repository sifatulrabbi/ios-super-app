import Foundation
#if os(iOS)
import UIKit
#endif

/// The terminal emulator on screen, behind a protocol so the connection logic is tested without one. The module's screen
/// model holds it, not the view, so what the shell printed is still there after a lock or a visit to another module, and
/// it keeps taking output while it is off screen.
@MainActor protocol TerminalDisplay: AnyObject {
    /// Bytes for the shell: what the user typed, and the emulator's own answers to the shell's questions.
    var onInput: (@MainActor (Data) -> Void)? { get set }
    /// The grid changed with the view's size.
    var onResize: (@MainActor (TerminalSize) -> Void)? { get set }
    /// Output from the shell.
    func feed(_ bytes: Data)
    /// Puts the emulator in its first state, for a new connection: a dropped one may have left it in a full-screen app's modes.
    func reset()
    func toggleKeyboard()
    /// Lets go of what draws it. Nothing is shown after.
    func close()
    #if os(iOS)
    var hostView: UIView { get }
    #endif
}
