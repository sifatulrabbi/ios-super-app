import Foundation
import Observation
import ModuleKit
import BrowserContracts

/// The Browser screen's state for its one shell session: every tab, which one is selected, the address being typed, and
/// whether the tabs window shows. The shell knows nothing about tabs; they all live here. The module holds the model
/// (`BrowserModule.screen`), so a PIN lock, which builds the screen again, finds the same tabs, the same live pages with
/// their history, the same address being typed, and the tabs window if it showed.
///
/// - **Back** (the shell's Back and a left-edge swipe): the tabs window closes; else the page goes back; else, at the
///   page's first entry, the tab goes home (`BrowserTab.isAtHome`); at home `canGoBack` is false, so the shell goes to
///   its Home. **Forward** (a right-edge swipe) leaves home for the page, else the page goes forward.
/// - **The address:** one draft serves whichever field shows, the home screen's search field or the "i" sheet's address
///   (never both). A search from home loads into the tab's page, so Back revisits the page left behind, then home.
///
/// - **Loading** (`load()`): the tabs come from the module's `BrowserTabWriter` once per model. No page is made until a
///   tab is shown. A first run, or a file with no tabs, starts with one blank tab.
/// - **Saving**: every change to the list (open, close, select) and every new address or title of a tab hands the whole
///   list to the writer, which writes it off the main actor. What is saved of a tab is its last page that loaded for
///   sure (`BrowserTab.saved`), never a blank or failed state. Nothing is saved until a load succeeded.
/// - **Memory**: at most `liveLimit` tabs keep a page; showing another lets the least recently shown one go, and a memory
///   warning lets every page go but the selected tab's. A tab let go keeps its history in memory and gets it back when
///   shown again.
/// - **Media** (ISA-90): the selected tab's audio and video keep playing when the screen goes away (the shell's Home,
///   Recents, a lock). When the app leaves the foreground, audio plays on, and so does a video in picture in picture;
///   WebKit pauses an inline video then and plays it again on the return. A tab left behind pauses: another tab shown, a
///   new tab, or Back to its home screen. A page let go (`close()`, the live limit) stops with it.
/// - **Recents**: the selected tab's title (else its host, else "New Tab") is the session's activity title.
/// - `close()` lets every page go and ignores everything after; the saved tabs stay.
@MainActor @Observable final class BrowserScreenModel {
    enum LoadState: Equatable {
        case loading
        case ready
        /// The tabs couldn't be read. Nothing is shown or saved, so the file is left for a later fix to read.
        case unreadable
    }

    /// Each web view has a web content process of its own, often 50 to 150 MB, so only a few stay live.
    nonisolated static let defaultLiveLimit = 3
    nonisolated static let defaultTabLimit = 50
    /// The longest Recents title; a longer one is cut.
    nonisolated static let maxActivityTitleLength = 120

    /// nil when the workspace ID names no store; the module's start fails first, so this screen isn't normally built.
    @ObservationIgnored private let engine: (any BrowserEngine)?
    @ObservationIgnored private let writer: BrowserTabWriter
    @ObservationIgnored private let shell: ShellInteraction
    @ObservationIgnored let liveLimit: Int
    @ObservationIgnored let tabLimit: Int

    private(set) var tabs: [BrowserTab] = []
    private(set) var selectedTabID: String?
    private(set) var loadState = LoadState.loading
    /// There is no engine, or it couldn't make a page (the module stopped, say).
    private(set) var pageUnavailable = false
    /// What the address field holds. While the user edits it, page changes leave it alone.
    var addressDraft = ""
    private(set) var isEditingAddress = false
    /// The last address typed was one the Browser doesn't open.
    private(set) var refusedAddress = false
    /// A new tab asks for the home screen's search field; the view gives it focus and sets this back.
    var wantsAddressFocus = false
    /// The tabs window shows instead of the page. Kept here, not in the view, so it survives a lock.
    private(set) var showingTabs = false
    /// The "i" sheet shows. Here, not in the view, because the bar's "i" button may only call the model (AUTHORING's
    /// action rule); leaving the screen (a lock, Home) closes it, as a lock closes any sheet.
    var showingInfo = false
    private(set) var isClosed = false

    /// The load, made once and kept by the model rather than run in the view's `.task`. SwiftUI cancels that task when the
    /// screen goes away (a lock, Home); a load run there could stop partway and leave the model loading for good, with
    /// every later call returning at once. Here a cancelled view only stops waiting. `close()` cancels it.
    @ObservationIgnored private(set) var loading: Task<Void, Never>?
    /// `ULID.new` in the app; tests make it fail.
    @ObservationIgnored private let makeTabID: () throws -> String
    /// The search engine in use, read at each search (`BrowserSearchEngineSetting.current` in the app).
    @ObservationIgnored private let searchEngine: @MainActor () -> SearchEngine
    @ObservationIgnored private var owner: BrowserTabWriter.Owner?
    @ObservationIgnored private var lastSaved: SavedTabs?
    @ObservationIgnored private var lastActivityTitle: String?
    @ObservationIgnored private var showCounter = 0
    /// The latest opening of the screen seen (`ModuleSession.opening`), by `follow` or OpenURL's `openTab`. The shell keeps
    /// a screen's destination for as long as that opening lasts, so a lock's rebuild hands it over again; this keeps it
    /// from dragging the user back to a tab they left, and lets a later opening win over one still waiting for the tabs.
    @ObservationIgnored private var latestOpening: Int?

    init(
        engine: (any BrowserEngine)?,
        writer: BrowserTabWriter,
        shell: ShellInteraction,
        liveLimit: Int = BrowserScreenModel.defaultLiveLimit,
        tabLimit: Int = BrowserScreenModel.defaultTabLimit,
        searchEngine: @escaping @MainActor () -> SearchEngine = { BrowserSettings.defaultValue.searchEngine },
        makeTabID: @escaping () throws -> String = ULID.new
    ) {
        self.makeTabID = makeTabID
        self.searchEngine = searchEngine
        self.engine = engine
        self.writer = writer
        self.shell = shell
        self.liveLimit = max(1, liveLimit)
        self.tabLimit = max(1, tabLimit)
    }

    // MARK: The selected tab

    var selectedTab: BrowserTab? { tabs.first { $0.id == selectedTabID } }
    var page: (any BrowserPage)? { selectedTab?.page }
    var state: BrowserPageState { selectedTab?.state ?? BrowserPageState() }
    var failure: BrowserLoadFailure? { selectedTab?.failure }
    var canOpenTab: Bool { loadState == .ready && !isClosed && tabs.count < tabLimit }
    /// The selected tab shows the home screen.
    var isAtHome: Bool { selectedTab?.isAtHome ?? false }
    /// The selected tab shows its page rather than home.
    private var isOffHome: Bool { selectedTab.map { !$0.isAtHome } ?? false }
    /// The page shows: not at home, not in the tabs window.
    private var isShowingPage: Bool { !isClosed && !showingTabs && isOffHome }
    /// The "i" button: the page's address to copy or edit.
    var canShowInfo: Bool { isShowingPage }
    var canReload: Bool { isShowingPage && state.url != nil }
    /// Stop instead of Reload, and the progress line, while the page on show loads.
    var showsLoading: Bool { isShowingPage && state.isLoading }
    var canShowTabs: Bool { loadState == .ready && !isClosed }
    var canGoBack: Bool { !isClosed && (showingTabs || isOffHome) }
    /// Off home, only the live page's own forward entry counts: with no page (none could be made), forward does nothing.
    var canGoForward: Bool {
        guard !isClosed, !showingTabs, let tab = selectedTab else { return false }
        return tab.isAtHome ? tab.hasPageToShow : tab.page?.state.canGoForward == true
    }

    // MARK: Loading

    /// Reads the tabs, once per model. Every call waits for the one load; a call from a view task that was cancelled stops
    /// waiting, but the load goes on. A load that failed isn't tried again by a later call (the screen says so instead).
    func load() async {
        if loading == nil {
            loading = Task { await self.performLoad() }
        }
        await loading?.value
    }

    private func performLoad() async {
        guard !isClosed else { return }
        let loaded: (tabs: SavedTabs, owner: BrowserTabWriter.Owner)
        do {
            loaded = try await writer.load()
        } catch {
            loadState = .unreadable
            return
        }
        guard !isClosed else { return }
        owner = loaded.owner
        lastSaved = loaded.tabs
        tabs = loaded.tabs.tabs.map { saved in track(BrowserTab(id: saved.id, url: saved.url, title: saved.title)) }
        selectedTabID = tabs.first { $0.id == loaded.tabs.selectedID }?.id ?? tabs.first?.id
        loadState = .ready
        if tabs.isEmpty, let tab = makeBlankTab() {
            tabs.append(tab)
            selectedTabID = tab.id
        }
        syncAddressBar()
        tabsChanged()
    }

    /// What the screen calls with its session's destination and opening each time it is built (ISA-76). Each opening is
    /// followed once: a lock's rebuild of it does nothing, and a new route, even to the same tab, selects it again. A
    /// `tab:<ulid>` selects that tab once the tabs are read, closing the tabs window and the "i" sheet, unless a later
    /// opening came meanwhile. A tab that is gone leaves the Browser where it is; a tab OpenURL is adding right then is
    /// selected by `openTab` when it arrives.
    func follow(destination: String?, opening: Int) async {
        // Strictly newer: the same opening again is a rebuild.
        guard latestOpening.map({ opening > $0 }) ?? true else { return }
        latestOpening = opening
        guard let destination, let id = BrowserDestination.tabID(from: destination) else { return }
        await load()
        guard !isClosed, latestOpening == opening, tabs.contains(where: { $0.id == id }) else { return }
        showingInfo = false
        selectTab(id: id)
    }

    /// Shows the selected tab, making its page if it has none. Safe to repeat; does nothing before the load.
    func preparePage() {
        guard let tab = selectedTab else { return }
        show(tab)
    }

    // MARK: Tabs

    /// A new tab after the last one, on the home screen, selected, with the search field asking for focus. Closes the
    /// tabs window. Does nothing at `tabLimit`.
    func openTab() {
        guard canOpenTab, let tab = makeBlankTab() else { return }
        selectedTab?.page?.pauseMedia()
        tabs.append(tab)
        selectedTabID = tab.id
        showingTabs = false
        endEditing()
        wantsAddressFocus = true
        show(tab)
        tabsChanged()
    }

    /// The tab list is read and has no room for another tab.
    var isFull: Bool { loadState == .ready && !isClosed && tabs.count >= tabLimit }

    /// OpenURL (ISA-76): a new tab `id` after the last one, on `url`'s page, selected with the tabs window and the "i"
    /// sheet closed; the tab left behind pauses, as with any new tab. `opening` is the session the shell showed it in:
    /// when a later opening came meanwhile (another OpenURL, a route), the tab is added but not selected, so the last call
    /// wins. The tab keeps `url` from the start, so it is saved with it and loads it whenever its page is made, even if no
    /// page can be made right now. Call it after `load()`: unread or unreadable tabs can't take it (`couldNotOpen`), and
    /// neither can a full list (`tabLimitReached`). A closed model (its module stopped) is `unavailable`, as the Browser
    /// is to the caller.
    func openTab(id: String, loading url: URL, opening: Int) throws {
        guard !isClosed else { throw CapabilityError.unavailable(OpenURL.id) }
        guard loadState == .ready else { throw OpenURL.Failure.couldNotOpen }
        guard !isFull else { throw OpenURL.Failure.tabLimitReached }
        let tab = track(BrowserTab(id: id, url: url))
        tabs.append(tab)
        // The opening the screen may have followed already (it couldn't find the tab yet), or a newer one.
        if latestOpening.map({ opening >= $0 }) ?? true {
            latestOpening = opening
            selectedTab?.page?.pauseMedia()
            selectedTabID = id
            showingTabs = false
            showingInfo = false
            endEditing()
            show(tab)
        }
        tabsChanged()
    }

    /// The agent's page actions (ISA-106): selects tab `id` with the tabs window and the "i" sheet closed, and makes its
    /// page if it has none. `opening` is the session the shell showed it in; when a later opening came meanwhile, that one
    /// keeps the screen, as with `openTab(id:loading:opening:)`. Nil when the tab is gone. Call it after `load()`.
    func bringForward(id: String, opening: Int) -> BrowserTab? {
        guard !isClosed, let tab = tabs.first(where: { $0.id == id }) else { return nil }
        guard latestOpening.map({ opening >= $0 }) ?? true else { return tab }
        latestOpening = opening
        showingInfo = false
        selectTab(id: id)
        show(tab)
        return tab
    }

    /// Selects the tab and closes the tabs window.
    func selectTab(id: String) {
        guard !isClosed, let tab = tabs.first(where: { $0.id == id }) else { return }
        showingTabs = false
        guard id != selectedTabID else { return }
        selectedTab?.page?.pauseMedia()
        selectedTabID = id
        endEditing()
        show(tab)
        tabsChanged()
    }

    func showTabs() {
        guard canShowTabs else { return }
        endEditing()
        showingTabs = true
    }

    /// The "i" sheet, with the page's address in its field.
    func showInfo() {
        guard canShowInfo else { return }
        endEditing()
        showingInfo = true
    }

    func hideTabs() {
        showingTabs = false
    }

    /// Closes every tab and leaves one on the home screen, selected, with the tabs window closed. That tab is made first:
    /// if it can't be (no ID could be made), nothing closes.
    func closeAllTabs() {
        guard canShowTabs, let blank = makeBlankTab() else { return }
        for tab in tabs { tab.close() }
        tabs = [blank]
        selectedTabID = blank.id
        showingTabs = false
        endEditing()
        show(blank)
        tabsChanged()
    }

    /// Closes the tab and lets its page go. Closing the selected tab selects the one to its right, or to its left when it
    /// was the last; closing the only tab leaves a fresh one on the home screen, so there is always a tab to show. That
    /// tab is made first: if it can't be (no ID could be made), the last tab stays open.
    func closeTab(id: String) {
        guard !isClosed, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        var replacement: BrowserTab?
        if tabs.count == 1 {
            guard let blank = makeBlankTab() else { return }
            replacement = blank
        }
        let wasSelected = id == selectedTabID
        tabs[index].close()
        tabs.remove(at: index)
        if let replacement {
            tabs.append(replacement)
            selectedTabID = replacement.id
        } else if wasSelected {
            selectedTabID = tabs[min(index, tabs.count - 1)].id
        }
        if wasSelected {
            endEditing()
            if let tab = selectedTab { show(tab) }
        }
        tabsChanged()
    }

    /// The memory warning: every page but the selected tab's is let go, keeping its history.
    func releaseHiddenPages() {
        guard !isClosed else { return }
        for tab in tabs where tab.id != selectedTabID { tab.release() }
    }

    /// A new blank tab, not yet in the list; nil when no ID can be made.
    private func makeBlankTab() -> BrowserTab? {
        guard let id = try? makeTabID() else { return nil }
        return track(BrowserTab(id: id))
    }

    private func track(_ tab: BrowserTab) -> BrowserTab {
        tab.onPageEvent = { [weak self] tab in self?.pageEvent(on: tab) }
        return tab
    }

    /// Marks the tab the most recently shown, lets the least recently shown other pages go until there is room for its
    /// page within `liveLimit`, then makes its page if it has none. Letting go comes first, so there are never more than
    /// `liveLimit` web views, not even while the new one is made.
    private func show(_ tab: BrowserTab) {
        guard !isClosed, !pageUnavailable else { return }
        showCounter += 1
        tab.lastShown = showCounter
        var others = tabs.filter { $0.page != nil && $0.id != tab.id }.sorted { $0.lastShown < $1.lastShown }
        while others.count + 1 > liveLimit, !others.isEmpty {
            others.removeFirst().release()
        }
        guard tab.page == nil else { return }
        do {
            guard let engine else { throw BrowserStoreIDError.invalidWorkspaceID }
            try tab.makePage(using: engine)
        } catch {
            pageUnavailable = true
        }
    }

    // MARK: The address

    func beginEditingAddress() {
        guard !isClosed else { return }
        isEditingAddress = true
    }

    /// Opens what was typed in the selected tab: a web address, or a search with the saved engine. From home it loads into
    /// the tab's page, so WebKit drops the page's forward list and Back revisits the page left behind. A refused scheme
    /// leaves the page as it is and says why.
    func submitAddress() {
        guard !isClosed, let tab = selectedTab else { return }
        switch BrowserAddress.resolve(addressDraft, searchEngine: searchEngine()) {
        case .empty:
            return
        case .refused:
            refusedAddress = true
        case let .load(url):
            load(url, in: tab)
        }
    }

    /// Shows the tab's page instead of its home screen, or its home screen again: an action needs the page on screen before
    /// it loads anything there.
    func setAtHome(_ atHome: Bool, _ tab: BrowserTab) {
        guard !isClosed, tab.isAtHome != atHome else { return }
        if atHome { tab.goHome() } else { tab.leaveHome() }
        tabsChanged()
    }

    /// Loads `url` in the tab, leaving its home screen. In the selected tab it replaces an address being typed.
    func load(_ url: URL, in tab: BrowserTab) {
        guard !isClosed else { return }
        if tab.id == selectedTabID {
            refusedAddress = false
            isEditingAddress = false
            addressDraft = Self.display(url)
        }
        let wasAtHome = tab.isAtHome
        tab.leaveHome()
        show(tab)
        tab.load(url)
        if wasAtHome { tabsChanged() }
    }

    /// The field gaining focus starts an edit. Focus leaving the "i" sheet's address while still editing (a tap elsewhere,
    /// say, not Go) works like Cancel: the page's address comes back. Go and Cancel end the edit first, so their own focus
    /// change does nothing. Two things outlive focus leaving: a search being typed at home (only Cancel empties it, so a
    /// drag that puts the keyboard away keeps it, and so does a lock), and a refused address with its reason, to be fixed
    /// (Return itself can take the focus away).
    func addressFocusChanged(_ focused: Bool) {
        if focused {
            beginEditingAddress()
        } else if isEditingAddress, !refusedAddress, !isAtHome {
            cancelEditingAddress()
        }
    }

    /// Puts the page's address back in the field.
    func cancelEditingAddress() {
        endEditing()
    }

    private func endEditing() {
        isEditingAddress = false
        refusedAddress = false
        syncAddressBar()
    }

    /// Puts the selected tab's address in the field, unless the user is editing it.
    private func syncAddressBar() {
        guard !isEditingAddress else { return }
        addressDraft = pageAddress
    }

    /// The shell's Back; see the type's notes.
    func goBack() {
        guard !isClosed else { return }
        if showingTabs {
            hideTabs()
            return
        }
        guard let tab = selectedTab, !tab.isAtHome else { return }
        // The live page's own history; with no page (none could be made), Back still reaches home and leaves.
        if let page = tab.page, page.state.canGoBack {
            tab.goBack()
        } else {
            tab.goHome()
            endEditing()
            tabsChanged()
        }
    }

    /// A right-edge swipe; see the type's notes.
    func goForward() {
        guard canGoForward, let tab = selectedTab else { return }
        if tab.isAtHome {
            tab.leaveHome()
            endEditing()
            tabsChanged()
        } else {
            tab.goForward()
        }
    }

    func reload() { page?.reload() }
    func stopLoading() { page?.stopLoading() }
    /// The screen went away (the shell's Home, Recents, a lock): the "i" sheet closes. Audio and video play on (ISA-90),
    /// over the PIN gate too, and audio in the background (see the type's notes); only a tab left behind inside the
    /// Browser pauses (`pauseMedia()`).
    func screenDisappeared() {
        guard !isClosed else { return }
        showingInfo = false
    }

    /// Loads the address that failed, or reloads when the failure didn't name one.
    func retry() {
        guard !isClosed else { return }
        selectedTab?.retry()
        syncAddressBar()
    }

    // MARK: Saving and closing

    /// Hands the tabs to the writer and waits until they are written. For `willDrop` and the trip to the background.
    func flush() async {
        saveIfChanged()
        await writer.flush()
    }

    /// Lets every page go, cancels a load still running (so no task of the model outlives a stop), and ignores everything
    /// after. The saved tabs stay. Safe to repeat.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        loading?.cancel()
        for tab in tabs { tab.close() }
    }

    private func pageEvent(on tab: BrowserTab) {
        guard !isClosed else { return }
        if tab.id == selectedTabID { syncAddressBar() }
        tabsChanged()
    }

    /// Saves the list if what is saved of it changed, and updates the Recents title.
    private func tabsChanged() {
        saveIfChanged()
        updateActivityTitle()
    }

    private func saveIfChanged() {
        guard !isClosed, loadState == .ready, let owner else { return }
        let snapshot = SavedTabs(tabs: tabs.map(\.saved), selectedID: selectedTabID)
        guard snapshot != lastSaved else { return }
        lastSaved = snapshot
        writer.save(snapshot, from: owner)
    }

    /// Only the model that loaded last sets the title: a model a new session replaced keeps its pages until its
    /// `willDrop` runs, and a late title on one of them must not become the new session's Recents title.
    private func updateActivityTitle() {
        guard !isClosed, let owner, writer.isOwner(owner), let tab = selectedTab else { return }
        let title = String(tab.displayTitle.prefix(Self.maxActivityTitleLength))
        guard title != lastActivityTitle else { return }
        lastActivityTitle = title
        shell.setActivityTitle(title)
    }

    /// The address the "i" sheet shows and copies: empty at home; while a failure shows, the address that failed (WebKit's
    /// own address goes back to the last page).
    var pageAddress: String {
        guard let tab = selectedTab, !tab.isAtHome else { return "" }
        if let failingURL = tab.shownFailure?.url { return Self.display(failingURL) }
        return tab.state.url.map(Self.display) ?? ""
    }

    private static func display(_ url: URL) -> String {
        url.absoluteString == "about:blank" ? "" : url.absoluteString
    }
}
