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
    /// Pauses audio and video, for when the screen goes away (Home, Recents, a lock).
    func pauseMedia()
    /// The page's history, to give a new page with `restore(_:)`; nil once closed, or when WebKit has none.
    func history() -> BrowserHistory?
    /// Puts back a history taken from another page and loads its current entry.
    func restore(_ history: BrowserHistory)
    /// Stops the page for good and lets its web view go, so the data store can be removed. Safe to repeat.
    func close()
}

enum BrowserEngineError: Error, Equatable {
    /// `shutDown()` ran: the module stopped, and no page may reopen the account's store.
    case shutDown
    /// The VPN is on and there is no proxy to send pages through.
    case noProxy
}

/// Makes pages on the account's data store. Built in the module's `init`, so it holds only the store's identifier until
/// the first page needs the store.
@MainActor protocol BrowserEngine: AnyObject, Sendable {
    func makePage() throws -> any BrowserPage
    /// Closes every page it made and lets the store go. After this `makePage()` throws. Safe to repeat.
    func shutDown()
}

/// An engine whose pages all go through a proxy. `makePage()` throws `noProxy` until `prepare()` succeeded and `use(_:)`
/// gave it one.
@MainActor protocol BrowserVPNEngine: BrowserEngine {
    /// Gets what every page needs to stay on the proxy. Safe to repeat.
    func prepare() async throws
    /// The proxy for every page from now on, open ones included; a renewed login comes this way too.
    func use(_ proxy: BrowserProxy)
}
