import CoreGraphics
import Foundation
#if canImport(UIKit)
import UIKit
typealias PlatformView = UIView
#else
import AppKit
typealias PlatformView = NSView
#endif

/// What the screen shows about its page.
struct BrowserPageState: Equatable, Sendable {
    var url: URL?
    var title = ""
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    /// 0 to 1, while `isLoading`.
    var progress = 0.0
}

/// What a page tells its screen.
enum BrowserPageEvent: Equatable, Sendable {
    /// The address, title, history, or loading progress changed.
    case stateChanged(BrowserPageState)
    /// A navigation began, so an earlier failure no longer applies.
    case started
    /// A navigation failed. `failingURL` is what Retry loads.
    case failed(BrowserLoadFailure, failingURL: URL?)
}

/// A page's back and forward history, as WebKit hands it out (`WKWebView.interactionState`), so a tab whose web view was
/// let go comes back with its history. Opaque, kept in memory only, never saved: WebKit's format has no version and holds
/// every address in the history.
struct BrowserHistory {
    let value: Any
}

/// One tab's web content. The real one wraps a `WKWebView` (`WebKitBrowserPage`); tests use a fake, so the screen and the
/// module are tested without WebKit.
@MainActor protocol BrowserPage: AnyObject {
    var state: BrowserPageState { get }
    var onEvent: ((BrowserPageEvent) -> Void)? { get set }
    /// The view to show, or nil once the page is closed.
    var hostView: PlatformView? { get }
    func load(_ url: URL)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    /// Pauses audio and video, for a tab left behind: another tab shown, a new tab, or Back to the tab's home screen.
    /// The Browser doesn't call it when its screen or the app goes away (ISA-90); WebKit itself pauses a video playing in
    /// the page while the app is away, but not audio or picture in picture.
    func pauseMedia()
    /// A page has arrived: the history has an entry. False while the first load is still on its way.
    var hasHistory: Bool { get }
    /// The user can see the view: it is in a window with some size, and the app is active. False while the app is locked,
    /// since the lock takes the whole shell off screen, and in the background.
    var isOnScreen: Bool { get }
    /// Runs `body` (an async JavaScript function's body, from `BrowserPageScript`) in the page's main frame, with
    /// `arguments` as its variables, and answers with the text it returns. The script shares the page's DOM, not its
    /// variables. A page that hangs never answers, so the caller sets a limit.
    func runScript(_ body: String, arguments: [String: Any]) async throws -> String
    /// A picture of what the view shows. May never answer for a view off screen, so the caller sets a limit.
    func snapshot() async throws -> CGImage
    /// The page's history, to give a new page with `restore(_:)`; nil once closed, or when WebKit has none.
    func history() -> BrowserHistory?
    /// Puts back a history taken from another page and loads its current entry.
    func restore(_ history: BrowserHistory)
    /// Stops the page for good, its audio and video too, and lets its web view go, so the data store can be removed. Safe
    /// to repeat.
    func close()
}

enum BrowserPageError: Error, Equatable {
    /// The page was closed, so there is nothing to run a script in or picture.
    case closed
    /// The script returned something other than text, or WebKit made no picture and gave no reason.
    case noAnswer
}

enum BrowserEngineError: Error, Equatable {
    /// `shutDown()` ran: the module stopped, and no page may reopen the account's store.
    case shutDown
}

/// Makes pages on the account's data store. Built in the module's `init`, so it holds only the store's identifier until
/// the first page needs the store.
@MainActor protocol BrowserEngine: AnyObject, Sendable {
    func makePage() throws -> any BrowserPage
    /// Closes every page it made and lets the store go. After this `makePage()` throws. Safe to repeat.
    func shutDown()
}
