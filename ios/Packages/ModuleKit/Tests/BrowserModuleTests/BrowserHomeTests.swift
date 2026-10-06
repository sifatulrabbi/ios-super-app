import Foundation
import Testing
import ModuleKit
@testable import BrowserModule

/// ISA-86: the Browser without an address bar. A tab's home screen as the first step of Back, forward from home, a
/// search from home, the tabs window as a screen that Back closes, Close all, and which bar buttons are dimmed.
@MainActor struct BrowserHomeTests {
    private let a = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
    private let b = "01J9ZQ3M6V8X0B2C4D5E6F7G8B"
    private let one = URL(string: "http://127.0.0.1:8080/one")!
    private let two = URL(string: "http://127.0.0.1:8080/two")!

    private var twoTabs: SavedTabs {
        SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One"), SavedTab(id: b, url: two, title: "Two")], selectedID: b)
    }

    /// A fresh model with one tab at home and its page made.
    private func freshModel(repository: InMemoryBrowserTabRepository? = nil, shell: ShellInteraction = TitleRecorder().shell) async throws -> (BrowserScreenModel, FakeBrowserEngine, FakeBrowserPage) {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository, shell: shell)
        model.preparePage()
        return (model, engine, try #require(engine.pages.first))
    }

    // MARK: Home

    @Test(.timeLimit(.minutes(1))) func aNewTabIsAtHomeWithInfoAndReloadDimmed() async throws {
        let (model, _, _) = try await freshModel()
        #expect(model.isAtHome)
        #expect(!model.canShowInfo)
        #expect(!model.canReload)
        #expect(!model.canGoBack, "At home the shell's Back goes to its Home")
        #expect(!model.canGoForward, "Nothing was shown yet")
        #expect(model.canShowTabs)
        #expect(model.canOpenTab)
        #expect(model.pageAddress == "")
    }

    @Test(.timeLimit(.minutes(1))) func aRestoredTabWithAnAddressShowsItsPageAndOneWithoutIsAtHome() async throws {
        let restored = SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One"), SavedTab(id: b, url: nil, title: "")], selectedID: a)
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: try await openRepository(restored))
        #expect(!model.isAtHome)
        #expect(model.canGoBack, "Back from the first page goes home")
        #expect(model.canShowInfo)
        model.selectTab(id: b)
        #expect(model.isAtHome)
    }

    @Test(.timeLimit(.minutes(1))) func backFromTheFirstPageGoesHomeThenTheShellTakesBack() async throws {
        let (model, _, page) = try await freshModel()
        search(model, for: one)
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        #expect(!model.isAtHome)
        #expect(model.canGoBack)
        #expect(model.canShowInfo)
        #expect(model.canReload)

        model.goBack()

        #expect(model.isAtHome)
        #expect(page.calls == [.load(one), .pauseMedia], "Home pauses the page and keeps it, with no goBack")
        #expect(!page.isClosed)
        #expect(!model.canGoBack)
        #expect(model.addressDraft == "", "The search field starts empty")
        model.goBack()
        #expect(page.calls == [.load(one), .pauseMedia], "At home Back does nothing here; the shell goes to its Home")
    }

    /// While at home, the page's own events (a load finishing behind the home screen) leave the search field alone.
    @Test(.timeLimit(.minutes(1))) func pageEventsAtHomeLeaveTheSearchFieldAlone() async throws {
        let (model, _, page) = try await freshModel()
        search(model, for: one)
        model.goBack()
        model.beginEditingAddress()
        model.addressDraft = "swi"
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        #expect(model.addressDraft == "swi")
        model.cancelEditingAddress()
        #expect(model.addressDraft == "", "Cancel at home empties the field")
    }

    /// Review finding: a search half typed at home survives focus leaving (a drag that puts the keyboard away, a lock's
    /// rebuild) and the page's own events; only Cancel empties it.
    @Test(.timeLimit(.minutes(1))) func aSearchBeingTypedAtHomeOutlivesFocusLeaving() async throws {
        let (model, _, page) = try await freshModel()
        model.addressFocusChanged(true)
        model.addressDraft = "swift tes"
        model.addressFocusChanged(false)
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        #expect(model.addressDraft == "swift tes")
        model.cancelEditingAddress()
        #expect(model.addressDraft == "")
    }

    /// Review finding: Back before the first page committed (so the page can't go back yet) goes home and stops that load,
    /// so nothing keeps loading or starts playing behind the home screen.
    @Test(.timeLimit(.minutes(1))) func goingHomeStopsALoadStillRunning() async throws {
        let (model, _, page) = try await freshModel()
        search(model, for: one)
        page.send(.stateChanged(BrowserPageState(url: one, isLoading: true, progress: 0.2)))
        model.goBack()
        #expect(model.isAtHome)
        #expect(page.calls == [.load(one), .stopLoading, .pauseMedia])
    }

    /// Review finding: with no live page (none could be made), the state kept from the page let go still says it could go
    /// back. Back must not call a missing page and get stuck: it goes home, and the next Back leaves the Browser.
    @Test(.timeLimit(.minutes(1))) func backWithNoPageStillGoesHomeAndForwardDoesNotStick() async throws {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(twoTabs))
        model.preparePage()
        let shown = try #require(model.page as? FakeBrowserPage)
        shown.send(.stateChanged(BrowserPageState(url: two, title: "Two", canGoBack: true, canGoForward: true)))
        model.selectTab(id: a)
        model.releaseHiddenPages()
        engine.failMakingPages = true
        model.selectTab(id: b)
        #expect(model.page == nil)
        #expect(model.state.canGoBack, "The kept state still says so")

        #expect(!model.canGoForward, "No page to go forward in")
        model.goBack()
        #expect(model.isAtHome)
        #expect(!model.canGoBack)
    }

    // MARK: The "i" sheet

    @Test(.timeLimit(.minutes(1))) func theInfoSheetOpensOnAPageAndClosesWhenTheScreenGoesAway() async throws {
        let (model, _, page) = try await freshModel()
        model.showInfo()
        #expect(!model.showingInfo, "Not at home")

        search(model, for: one)
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        model.beginEditingAddress()
        model.addressDraft = "half"
        model.showInfo()
        #expect(model.showingInfo)
        #expect(model.addressDraft == one.absoluteString, "The sheet starts with the page's address")

        model.screenDisappeared()
        #expect(!model.showingInfo, "A lock or Home closes it")
    }

    @Test(.timeLimit(.minutes(1))) func forwardFromHomeShowsTheSamePageWithoutReloading() async throws {
        let (model, engine, page) = try await freshModel()
        search(model, for: one)
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        model.goBack()
        #expect(model.canGoForward)

        model.goForward()

        #expect(!model.isAtHome)
        #expect(model.addressDraft == one.absoluteString)
        #expect(page.calls == [.load(one), .pauseMedia], "No load and no goForward: the page was there all along")
        #expect(engine.pages.count == 1)
        #expect(!model.canGoForward, "The page itself has no forward entry")
    }

    /// Change A: a search from home loads into the tab's existing page (no new web view), so WebKit drops the forward list
    /// and Back from the new page revisits the page left behind, then home.
    @Test(.timeLimit(.minutes(1))) func aSearchFromHomeLoadsIntoTheSamePageAndBackRevisitsThePageLeftBehind() async throws {
        let (model, engine, page) = try await freshModel()
        search(model, for: one)
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        model.goBack()

        search(model, for: two)
        page.send(.stateChanged(BrowserPageState(url: two, title: "Two", canGoBack: true)))

        #expect(!model.isAtHome)
        #expect(engine.pages.count == 1, "The same page")
        model.goBack()
        #expect(page.calls == [.load(one), .pauseMedia, .load(two), .goBack], "Back is the page's own: to page one")
        #expect(!model.isAtHome)
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedSearchStaysAtHome() async throws {
        let (model, _, page) = try await freshModel()
        model.addressDraft = "javascript:alert(1)"
        model.submitAddress()
        #expect(model.isAtHome)
        #expect(model.refusedAddress)
        #expect(page.calls.isEmpty)
    }

    /// A tab sent home saves no address and is "New Tab" in Recents, so a relaunch brings it back at home (D18).
    @Test(.timeLimit(.minutes(1))) func aTabSentHomeSavesNoAddressAndIsCalledNewTab() async throws {
        let repository = try await openRepository()
        let recorder = TitleRecorder()
        let (model, _, page) = try await freshModel(repository: repository, shell: recorder.shell)
        search(model, for: one)
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        await model.flush()
        #expect(repository.stored.tabs.map(\.url) == [one])
        #expect(recorder.titles.last == "One")

        model.goBack()
        await model.flush()

        let tab = try #require(model.tabs.first)
        #expect(repository.stored == SavedTabs(tabs: [SavedTab(id: tab.id, url: nil, title: "")], selectedID: tab.id))
        #expect(recorder.titles.last == BrowserTab.newTabTitle)
        #expect(tab.displayTitle == BrowserTab.newTabTitle)

        model.goForward()
        await model.flush()
        #expect(repository.stored.tabs.map(\.url) == [one], "Forward saves the page again")
        #expect(recorder.titles.last == "One")
    }

    // MARK: Loading, Reload and Stop

    @Test(.timeLimit(.minutes(1))) func loadingShowsOnlyForThePageOnShow() async throws {
        let (model, _, page) = try await freshModel()
        search(model, for: one)
        page.send(.stateChanged(BrowserPageState(url: one, isLoading: true, progress: 0.3)))
        #expect(model.showsLoading)

        model.showTabs()
        #expect(!model.showsLoading, "Not in the tabs window")
        model.hideTabs()
        model.goBack()
        #expect(!model.showsLoading, "Not at home, though the page still loads behind it")
        #expect(!model.canReload)
    }

    // MARK: The tabs window

    @Test(.timeLimit(.minutes(1))) func theTabsWindowTakesBackAndBackClosesIt() async throws {
        let (model, _, page) = try await freshModel()
        search(model, for: one)
        page.send(.stateChanged(BrowserPageState(url: one, canGoBack: true, canGoForward: true)))

        model.showTabs()
        #expect(model.showingTabs)
        #expect(model.canGoBack)
        #expect(!model.canGoForward, "No forward from the tabs window")
        #expect(!model.canShowInfo)

        model.goForward()
        model.goBack()

        #expect(!model.showingTabs)
        #expect(page.calls == [.load(one)], "Back closed the window; the page didn't move")
    }

    @Test(.timeLimit(.minutes(1))) func theTabsWindowAtHomeStillTakesBack() async throws {
        let (model, _, _) = try await freshModel()
        model.showTabs()
        #expect(model.canGoBack, "Back closes the window, not the Browser")
        model.goBack()
        #expect(!model.showingTabs)
        #expect(model.isAtHome)
    }

    @Test(.timeLimit(.minutes(1))) func choosingATabSelectsItAndClosesTheWindow() async throws {
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: try await openRepository(twoTabs))
        model.showTabs()
        model.selectTab(id: a)
        #expect(model.selectedTabID == a)
        #expect(!model.showingTabs)

        model.showTabs()
        model.selectTab(id: a)
        #expect(!model.showingTabs, "Choosing the tab already selected also goes back to it")
    }

    @Test(.timeLimit(.minutes(1))) func aNewTabFromTheTabsWindowClosesItAndAsksForTheSearchField() async throws {
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: try await openRepository(twoTabs))
        model.showTabs()
        model.openTab()
        #expect(!model.showingTabs)
        #expect(model.isAtHome)
        #expect(model.wantsAddressFocus)
        #expect(model.tabs.count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func closingATabKeepsTheWindowAndClosingTheLastLeavesAHomeTab() async throws {
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: try await openRepository(twoTabs))
        model.showTabs()
        model.closeTab(id: a)
        #expect(model.showingTabs)
        model.closeTab(id: b)
        #expect(model.tabs.count == 1)
        #expect(model.tabs.first?.isAtHome == true)
    }

    @Test(.timeLimit(.minutes(1))) func theTabsWindowWaitsForTheTabs() async throws {
        let repository = try await openRepository()
        repository.failLoads()
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: repository)
        #expect(!model.canShowTabs)
        model.showTabs()
        #expect(!model.showingTabs)
    }

    /// The window is the model's, which the module keeps across a lock's rebuild of the screen.
    @Test(.timeLimit(.minutes(1))) func theTabsWindowSurvivesARebuildOfTheScreen() async throws {
        let services = try TestServices()
        let repository = InMemoryBrowserTabRepository()
        let module = BrowserModule(context: services.context(), engine: FakeBrowserEngine(), repository: repository)
        try await module.start()
        let session = ModuleSession(id: "S1")
        _ = module.makeRootView(session: session)
        let model = try #require(module.screen.current)
        await model.load()
        model.showTabs()

        _ = module.makeRootView(session: session)

        #expect(module.screen.current === model)
        #expect(model.showingTabs)
        await module.stop()
    }

    // MARK: Close all

    @Test(.timeLimit(.minutes(1))) func closeAllLeavesOneHomeTabSavedAlone() async throws {
        let repository = try await openRepository(twoTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        model.selectTab(id: a)
        model.showTabs()

        model.closeAllTabs()

        #expect(model.tabs.count == 1)
        let tab = try #require(model.tabs.first)
        #expect(![a, b].contains(tab.id))
        #expect(model.selectedTabID == tab.id)
        #expect(tab.isAtHome)
        #expect(!model.showingTabs)
        #expect(engine.pages.count == 3)
        #expect(engine.pages.prefix(2).allSatisfy { $0.isClosed }, "Every old page went")
        #expect(engine.pages.last?.isClosed == false, "The home tab's page is made")
        await model.flush()
        #expect(repository.stored == SavedTabs(tabs: [SavedTab(id: tab.id, url: nil, title: "")], selectedID: tab.id))
    }

    @Test(.timeLimit(.minutes(1))) func closeAllDoesNothingWhenNoNewIDCanBeMade() async throws {
        struct NoRandom: Error {}
        let repository = try await openRepository(twoTabs)
        let engine = FakeBrowserEngine()
        let model = BrowserScreenModel(engine: engine, writer: BrowserTabWriter(repository: repository), shell: TitleRecorder().shell, makeTabID: { throw NoRandom() })
        await model.load()
        model.preparePage()
        model.showTabs()

        model.closeAllTabs()

        #expect(model.tabs.map(\.id) == [a, b])
        #expect(model.showingTabs)
        #expect(engine.pages.allSatisfy { !$0.isClosed })
    }

    @Test(.timeLimit(.minutes(1))) func aClosedModelIgnoresTheTabsWindowAndCloseAll() async throws {
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: try await openRepository(twoTabs))
        model.close()
        model.showTabs()
        model.closeAllTabs()
        #expect(!model.showingTabs)
        #expect(model.tabs.map(\.id) == [a, b])
        #expect(!model.canGoBack)
    }
}
