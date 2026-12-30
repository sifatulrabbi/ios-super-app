import Foundation
#if os(iOS)
import SwiftTerm
import UIKit

/// SwiftTerm's `TerminalView`. Its own row of keys above the keyboard (Esc, Ctrl, Tab, arrows) sends through the same
/// `send` as typing. The remote shell can't read or set this iPhone's clipboard: SwiftTerm's defaults deny both.
@MainActor final class SwiftTermDisplay: TerminalDisplay, TerminalViewDelegate {
    var onInput: (@MainActor (Data) -> Void)?
    var onResize: (@MainActor (TerminalSize) -> Void)?

    private let view: TerminalView

    init() {
        view = TerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        // Terminal programs draw for a dark screen, whatever the iPhone's appearance.
        view.overrideUserInterfaceStyle = .dark
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = .white
        view.accessibilityIdentifier = "terminalView"
        view.terminalDelegate = self
    }

    var hostView: UIView { view }

    func feed(_ bytes: Data) { view.feed(byteArray: [UInt8](bytes)[...]) }

    /// RIS, "reset to initial state".
    func reset() { view.feed(text: "\u{1b}c") }

    func toggleKeyboard() {
        if view.isFirstResponder { _ = view.resignFirstResponder() } else { _ = view.becomeFirstResponder() }
    }

    func close() {
        _ = view.resignFirstResponder()
        view.terminalDelegate = nil
        view.removeFromSuperview()
        // Always finishes at once: only the Metal renderer, which this doesn't use, can ask for another try.
        view.updateUiClosed()
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) { onInput?(Data(data)) }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { onResize?(TerminalSize(cols: newCols, rows: newRows)) }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
#else
/// The package also builds for macOS, only to run its tests; the Terminal runs on iOS.
@MainActor final class SwiftTermDisplay: TerminalDisplay {
    var onInput: (@MainActor (Data) -> Void)?
    var onResize: (@MainActor (TerminalSize) -> Void)?
    func feed(_ bytes: Data) {}
    func reset() {}
    func toggleKeyboard() {}
    func close() {}
}
#endif
