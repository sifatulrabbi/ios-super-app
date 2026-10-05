import Foundation
import Observation

/// The Browser screen's state for one session: its one page, the address bar, and the last failure. The module holds it
/// (`BrowserModule.screen`), so a PIN lock, which builds the screen again, finds the same page with its history and the
/// same address being typed. `close()` lets the page go; after it nothing reaches the page again.
@MainActor @Observable final class BrowserScreenModel {
    /// nil when the workspace ID names no store; the module's start fails first, so this screen isn't normally built.
    @ObservationIgnored private let engine: (any BrowserEngine)?
    /// Made the first time it is needed (the screen appears, or an address is opened).
    private(set) var page: (any BrowserPage)?
    private(set) var state = BrowserPageState()
    /// The last navigation's failure and the address that failed (what Retry loads), shown over the page until the next
    /// navigation starts. One value, so the two always change together.
    private var shownFailure: (reason: BrowserLoadFailure, url: URL?)?
    var failure: BrowserLoadFailure? { shownFailure?.reason }
    /// The last address typed was one the Browser doesn't open.
    private(set) var refusedAddress = false
    /// There is no engine, or it couldn't make a page (the module stopped, say).
    private(set) var pageUnavailable = false
    /// What the address bar holds. While the user edits it, page changes leave it alone.
    var addressDraft = ""
    private(set) var isEditingAddress = false
    private(set) var isClosed = false

    init(engine: (any BrowserEngine)?) {
        self.engine = engine
    }

    /// Makes the page if there is none yet. Safe to repeat.
    func preparePage() {
        guard page == nil, !isClosed, !pageUnavailable else { return }
        do {
            guard let engine else { throw BrowserStoreIDError.invalidWorkspaceID }
            let page = try engine.makePage()
            page.onEvent = { [weak self] event in self?.handle(event) }
            self.page = page
            state = page.state
        } catch {
            pageUnavailable = true
        }
    }

    func beginEditingAddress() {
        guard !isClosed else { return }
        isEditingAddress = true
    }

    /// Opens what was typed: a web address, or a search. A refused scheme leaves the page as it is and says why.
    func submitAddress() {
        guard !isClosed else { return }
        switch BrowserAddress.resolve(addressDraft) {
        case .empty:
            return
        case .refused:
            refusedAddress = true
        case let .load(url):
            refusedAddress = false
            isEditingAddress = false
            shownFailure = nil
            addressDraft = Self.display(url)
            preparePage()
            page?.load(url)
        }
    }

    /// The bar gaining focus starts an edit. Focus leaving while still editing (a tap on the page, say, not Go) works like
    /// Cancel: the page's address comes back. Go and Cancel end the edit first, so their own focus change does nothing.
    func addressFocusChanged(_ focused: Bool) {
        if focused {
            beginEditingAddress()
        } else if isEditingAddress {
            cancelEditingAddress()
        }
    }

    /// Puts the page's address back in the bar.
    func cancelEditingAddress() {
        isEditingAddress = false
        refusedAddress = false
        addressDraft = displayedAddress
    }

    func goBack() { page?.goBack() }
    func goForward() { page?.goForward() }
    func reload() { page?.reload() }
    func stopLoading() { page?.stopLoading() }
    /// The screen went away (Home, Recents, a lock): its audio and video pause, so a page nobody sees doesn't keep playing.
    func screenDisappeared() { page?.pauseMedia() }

    /// Loads the address that failed, or reloads when the failure didn't name one.
    func retry() {
        guard !isClosed, let url = shownFailure.map(\.url) else { return }
        shownFailure = nil
        if let url { page?.load(url) } else { page?.reload() }
    }

    /// Closes the page (which lets its web view go) and ignores everything after. Safe to repeat.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        page?.close()
        page = nil
    }

    private func handle(_ event: BrowserPageEvent) {
        guard !isClosed else { return }
        switch event {
        case let .stateChanged(newState):
            state = newState
        case .started:
            shownFailure = nil
        case let .failed(reason, url):
            shownFailure = (reason, url)
        }
        if !isEditingAddress { addressDraft = displayedAddress }
    }

    /// While a failure shows, the bar keeps the address that failed (WebKit's own address goes back to the last page).
    private var displayedAddress: String {
        if let failingURL = shownFailure?.url { return Self.display(failingURL) }
        return state.url.map(Self.display) ?? ""
    }

    private static func display(_ url: URL) -> String {
        url.absoluteString == "about:blank" ? "" : url.absoluteString
    }
}
