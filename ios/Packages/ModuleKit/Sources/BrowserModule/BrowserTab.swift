import Foundation
import Observation

/// One tab: its page when it has one, what the page last showed, and its own failure and Retry. The screen model
/// (`BrowserScreenModel`) owns every tab and decides when a tab's page is made and let go.
///
/// The page is made only when the tab is shown (`makePage(using:)`), so tabs restored after a relaunch open no web view
/// until they are looked at. `release()` lets the page go to free memory but keeps the history in memory, so showing the
/// tab again brings back the same pages; `close()` lets it go for good.
///
/// **Home:** a tab can show the Browser's home screen (a search field) instead of its page. Home is a step before the
/// page's first history entry, not a page of its own: Back from the first page goes home, forward from home shows the
/// page again, and the page with its history stays alive meanwhile. A tab at home is saved with no address and called
/// "New Tab", so it comes back at home after a relaunch.
@MainActor @Observable final class BrowserTab: Identifiable {
    /// A canonical ULID.
    let id: String
    /// The tab shows the home screen. True for a tab with no address; set by Back past the first page; cleared by a
    /// search or forward.
    private(set) var isAtHome: Bool
    private(set) var page: (any BrowserPage)?
    /// What the page shows, or last showed before it was let go. Restored tabs start with their saved address and title.
    private(set) var state: BrowserPageState
    /// The last navigation's failure and the address that failed (what Retry loads), shown over the page until the next
    /// navigation starts.
    private(set) var shownFailure: (reason: BrowserLoadFailure, url: URL?)?
    /// How many navigations the tab's pages have begun, so an action can tell that it started one.
    @ObservationIgnored private(set) var navigationsStarted = 0
    /// The number of the tab's latest ReadPage, whose refs are the ones that count.
    @ObservationIgnored private(set) var lastRead = 0
    /// Taken when the page is let go to free memory, given to the next page. Never saved.
    @ObservationIgnored private var history: BrowserHistory?
    /// When the tab was last shown, on the screen model's counter; the least recent live page is let go first.
    @ObservationIgnored var lastShown = 0
    /// Told about each event of this tab's page, after the tab has taken it in.
    @ObservationIgnored var onPageEvent: ((BrowserTab) -> Void)?
    /// The last page the tab showed for sure: its address and title, as saved. It changes only on a page state with a web
    /// address that has finished loading (or, for the title, that same address), never on a blank or failed state, so an
    /// offline relaunch or a load cut short can't save the tab blank.
    private var savedURL: URL?
    private var savedTitle: String

    init(id: String, url: URL? = nil, title: String = "") {
        self.id = id
        isAtHome = url == nil
        state = BrowserPageState(url: url, title: title)
        savedURL = url
        savedTitle = title
    }

    var failure: BrowserLoadFailure? { shownFailure?.reason }

    /// What is saved of the tab: no address while at home.
    var saved: SavedTab { isAtHome ? SavedTab(id: id, url: nil, title: "") : SavedTab(id: id, url: savedURL, title: savedTitle) }

    /// The page has something to show again (an address, not a blank page), so forward can leave home.
    var hasPageToShow: Bool {
        guard let url = state.url else { return false }
        return url.absoluteString != "about:blank"
    }

    /// Shows the home screen; the page keeps its history. A load still running stops (Back before a first page committed,
    /// say), and audio and video pause, so nothing keeps loading or playing behind the home screen.
    func goHome() {
        guard !isAtHome else { return }
        isAtHome = true
        if let page, page.state.isLoading { page.stopLoading() }
        page?.pauseMedia()
    }

    /// Shows the page again.
    func leaveHome() {
        isAtHome = false
    }

    /// What the tabs window and Recents call the tab: "New Tab" at home; else its page's title, else the saved one, else
    /// the host of its address, else "New Tab".
    var displayTitle: String {
        if isAtHome { return Self.newTabTitle }
        for title in [state.title, savedTitle] {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let host = (state.url ?? savedURL)?.host(), !host.isEmpty { return host }
        return Self.newTabTitle
    }

    /// The address the tab shows, or last showed; nil at home.
    var shownURL: URL? { isAtHome ? nil : (state.url ?? savedURL) }

    static let newTabTitle = "New Tab"

    /// Makes the page if there is none: from the kept history when the page was let go in this run, else from the saved
    /// address, else from the last one shown, else blank. Safe to repeat.
    func makePage(using engine: any BrowserEngine) throws {
        guard page == nil else { return }
        let page = try engine.makePage()
        page.onEvent = { [weak self] event in self?.handle(event) }
        self.page = page
        if let history {
            self.history = nil
            page.restore(history)
        } else if let url = savedURL ?? state.url {
            page.load(url)
        }
    }

    /// Lets the page go to free memory, keeping its history and what it showed (the saved address and title when the page
    /// last showed none), so `makePage` brings the same pages back.
    func release() {
        guard let page else { return }
        history = page.history()
        let last = state
        letPageGo(page)
        state = BrowserPageState(
            url: last.url ?? savedURL,
            title: last.title.isEmpty ? savedTitle : last.title,
            canGoBack: last.canGoBack,
            canGoForward: last.canGoForward
        )
    }

    /// Lets the page go for good.
    func close() {
        history = nil
        if let page { letPageGo(page) }
    }

    private func letPageGo(_ page: any BrowserPage) {
        page.onEvent = nil
        page.close()
        self.page = nil
    }

    /// Numbers a new read, which ends every earlier one's refs.
    func beginRead() -> Int {
        lastRead += 1
        return lastRead
    }

    /// Back and forward drop a shown failure themselves: a history entry of the same document (`pushState`, a `#fragment`)
    /// starts no navigation that would.
    func goBack() {
        shownFailure = nil
        page?.goBack()
    }

    func goForward() {
        shownFailure = nil
        page?.goForward()
    }

    func load(_ url: URL) {
        shownFailure = nil
        page?.load(url)
    }

    /// Loads the address that failed, or reloads when the failure didn't name one. Does nothing with no failure.
    func retry() {
        guard let failure = shownFailure else { return }
        shownFailure = nil
        if let url = failure.url { page?.load(url) } else { page?.reload() }
    }

    private func handle(_ event: BrowserPageEvent) {
        switch event {
        case let .stateChanged(newState):
            state = newState
            keepIfGood(newState)
        case .started:
            navigationsStarted += 1
            shownFailure = nil
        case let .failed(reason, url):
            shownFailure = (reason, url)
        }
        onPageEvent?(self)
    }

    /// A new address counts once its page has loaded (a load still going may yet fail); a title counts for the address
    /// already kept. A state with no address, or one the file wouldn't keep (`about:blank`, `data:`), changes nothing.
    private func keepIfGood(_ state: BrowserPageState) {
        guard let url = state.url, SavedTab.storedURL(url) != nil else { return }
        if url != savedURL {
            guard !state.isLoading else { return }
            savedURL = url
            savedTitle = state.title
        } else if !state.title.isEmpty {
            savedTitle = state.title
        }
    }
}
