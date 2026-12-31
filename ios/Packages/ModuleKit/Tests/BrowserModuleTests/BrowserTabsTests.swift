import Foundation
import Testing
import ModuleKit
@testable import BrowserModule

/// ISA-75: many tabs in the Browser's one session: loading and saving them, opening, switching and closing, which pages
/// stay live, the memory warning, the Recents title, that a replaced model can't overwrite the tabs, and that a load
/// outlives the view that started it.
@MainActor struct BrowserTabsTests {
    private let a = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
    private let b = "01J9ZQ3M6V8X0B2C4D5E6F7G8B"
    private let c = "01J9ZQ3M6V8X0B2C4D5E6F7G8C"
    private let one = URL(string: "http://127.0.0.1:8080/one")!
    private let two = URL(string: "http://127.0.0.1:8080/two")!
    private let three = URL(string: "http://127.0.0.1:8080/three")!

    /// Three saved tabs on pages one, two and three, the second selected.
    private var threeTabs: SavedTabs {
        SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One"), SavedTab(id: b, url: two, title: "Two"), SavedTab(id: c, url: three, title: "Three")], selectedID: b)
    }

    private func livePage(_ engine: FakeBrowserEngine, of model: BrowserScreenModel, _ id: String) -> FakeBrowserPage? {
        model.tabs.first { $0.id == id }?.page as? FakeBrowserPage
    }

    // MARK: Loading

    @Test(.timeLimit(.minutes(1))) func aFirstRunStartsWithOneBlankSelectedTabAndSavesIt() async throws {
        let repository = try await openRepository()
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)

        #expect(model.loadState == .ready)
        #expect(model.tabs.count == 1)
        let tab = try #require(model.tabs.first)
        #expect(ULID.isCanonical(tab.id))
        #expect(model.selectedTabID == tab.id)
        #expect(engine.pages.isEmpty, "No page until the tab is shown")
        await model.flush()
        #expect(repository.stored == SavedTabs(tabs: [SavedTab(id: tab.id, url: nil, title: "")], selectedID: tab.id))
    }

    /// Restored tabs open no web view until shown; the selected one then loads its saved address.
    @Test(.timeLimit(.minutes(1))) func savedTabsComeBackWithTheirSelectionAndOnlyTheShownOneGetsAPage() async throws {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs))

        #expect(model.tabs.map(\.id) == [a, b, c])
        #expect(model.tabs.map(\.displayTitle) == ["One", "Two", "Three"])
        #expect(model.selectedTabID == b)
        #expect(model.addressDraft == two.absoluteString)
        #expect(engine.pages.isEmpty)

        model.preparePage()
        model.preparePage()

        #expect(engine.pages.count == 1)
        #expect(engine.pages[0].calls == [.load(two)])
    }

    @Test(.timeLimit(.minutes(1))) func aSavedSelectionNamingNoTabSelectsTheFirst() async throws {
        var saved = threeTabs
        saved.selectedID = nil
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: try await openRepository(saved))
        #expect(model.selectedTabID == a)
    }

    /// A failed load shows the unreadable state, saves nothing (the file is left for a later fix), and a rebuild of the
    /// screen doesn't try again.
    @Test(.timeLimit(.minutes(1))) func aFailedLoadSavesNothingAndIsNotTriedAgain() async throws {
        let repository = try await openRepository(threeTabs)
        repository.failLoads()
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)

        #expect(model.loadState == .unreadable)
        #expect(model.tabs.isEmpty)
        model.openTab()
        model.preparePage()
        await model.load()
        await model.flush()

        #expect(repository.loads == 1)
        #expect(repository.saves.isEmpty)
        #expect(engine.pages.isEmpty)
    }

    /// SwiftUI's `.task` is cancelled when the screen goes away (a lock, Home). The load runs in the model's own task, so
    /// a view that stopped waiting doesn't stop it, and the next build's call waits for the same load to finish.
    @Test(.timeLimit(.minutes(1))) func aLoadWhoseViewWentAwayStillFinishes() async throws {
        let repository = try await openRepository(threeTabs)
        let gate = Gate()
        repository.holdNextLoad(until: gate)
        let model = BrowserScreenModel(engine: FakeBrowserEngine(), writer: BrowserTabWriter(repository: repository), shell: TitleRecorder().shell)

        let firstView = Task { await model.load() }
        #expect(await eventually { repository.loadsStarted == 1 })
        firstView.cancel()
        let rebuiltView = Task { () -> BrowserScreenModel.LoadState in
            await model.load()
            return model.loadState
        }
        gate.open()

        #expect(await rebuiltView.value == .ready, "The rebuilt view's call waited for the load")
        await firstView.value
        #expect(model.tabs.map(\.id) == [a, b, c])
        #expect(repository.loadsStarted == 1, "One load for the model")
    }

    /// Closing the model (its `willDrop`, from a stop or a Recents close) cancels a load still running, so no task of the
    /// model outlives the stop; the load, when it ends, changes nothing.
    @Test(.timeLimit(.minutes(1))) func closeCancelsALoadStillRunning() async throws {
        let repository = try await openRepository(threeTabs)
        let gate = Gate()
        repository.holdNextLoad(until: gate)
        let model = BrowserScreenModel(engine: FakeBrowserEngine(), writer: BrowserTabWriter(repository: repository), shell: TitleRecorder().shell)
        let view = Task { await model.load() }
        #expect(await eventually { repository.loadsStarted == 1 })

        model.close()

        #expect(model.loading?.isCancelled == true)
        gate.open()
        await view.value
        #expect(model.tabs.isEmpty)
        #expect(model.loadState == .loading)
    }

    // MARK: Opening, switching, closing

    @Test(.timeLimit(.minutes(1))) func openingATabSelectsItAsksForTheBarAndSavesTheList() async throws {
        let repository = try await openRepository(threeTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        let shown = try #require(livePage(engine, of:model, b))

        model.openTab()

        #expect(model.tabs.count == 4)
        let new = try #require(model.tabs.last)
        #expect(model.selectedTabID == new.id)
        #expect(model.wantsAddressFocus)
        #expect(model.addressDraft == "")
        #expect((new.page as? FakeBrowserPage)?.calls == [], "The new tab is shown, blank: its page loads nothing")
        #expect(shown.calls.last == .pauseMedia, "The tab left behind stops playing")
        await model.flush()
        #expect(repository.stored.tabs.map(\.id) == [a, b, c, new.id])
        #expect(repository.stored.selectedID == new.id)
    }

    @Test(.timeLimit(.minutes(1))) func switchingShowsTheOtherTabsAddressEndsAnEditAndSavesTheSelection() async throws {
        let repository = try await openRepository(threeTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        model.addressFocusChanged(true)
        model.addressDraft = "not finished"

        model.selectTab(id: c)

        #expect(model.selectedTabID == c)
        #expect(!model.isEditingAddress)
        #expect(model.addressDraft == three.absoluteString)
        #expect(livePage(engine, of:model, c)?.calls == [.load(three)])
        await model.flush()
        #expect(repository.stored.selectedID == c)
    }

    /// ISA-90 keeps this pause: the tab left behind stops playing, so only the tab on show (or in the background, the one
    /// last shown) plays. Selecting the tab already shown pauses nothing.
    @Test(.timeLimit(.minutes(1))) func switchingTabsPausesTheTabLeftBehindAndNothingElse() async throws {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs))
        model.preparePage()
        let left = try #require(livePage(engine, of: model, b))

        model.selectTab(id: b)
        #expect(left.calls == [.load(two)], "Selecting the tab on show pauses nothing")

        model.selectTab(id: c)

        #expect(left.calls == [.load(two), .pauseMedia], "Paused, not closed: its page stays live")
        #expect(livePage(engine, of: model, c)?.calls == [.load(three)], "The tab now shown isn't paused")
    }

    @Test(.timeLimit(.minutes(1))) func closingTheSelectedTabSelectsItsRightNeighborOrItsLeftWhenLast() async throws {
        let repository = try await openRepository(threeTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        let closing = try #require(livePage(engine, of:model, b))

        model.closeTab(id: b)
        #expect(model.tabs.map(\.id) == [a, c])
        #expect(model.selectedTabID == c)
        #expect(closing.calls.last == .close)
        #expect(model.addressDraft == three.absoluteString)

        model.closeTab(id: c)
        #expect(model.selectedTabID == a)
        await model.flush()
        #expect(repository.stored == SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One")], selectedID: a))
    }

    @Test(.timeLimit(.minutes(1))) func closingAHiddenTabKeepsTheSelection() async throws {
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: try await openRepository(threeTabs))
        model.closeTab(id: a)
        #expect(model.tabs.map(\.id) == [b, c])
        #expect(model.selectedTabID == b)
    }

    /// There is always a tab to show: closing the only one leaves a fresh blank one.
    @Test(.timeLimit(.minutes(1))) func closingTheLastTabLeavesAFreshBlankOne() async throws {
        let repository = try await openRepository(SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One")], selectedID: a))
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: repository)

        model.closeTab(id: a)

        #expect(model.tabs.count == 1)
        let blank = try #require(model.tabs.first)
        #expect(blank.id != a)
        #expect(model.selectedTabID == blank.id)
        #expect(blank.state.url == nil)
        await model.flush()
        #expect(repository.stored.tabs.map(\.id) == [blank.id])
    }

    /// The blank tab that replaces the last one is made first: when no ID can be made for it, the last tab stays, and the
    /// list is never empty with a selection naming no tab.
    @Test(.timeLimit(.minutes(1))) func closingTheLastTabKeepsItWhenNoNewIDCanBeMade() async throws {
        struct NoRandom: Error {}
        let repository = try await openRepository(SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One")], selectedID: a))
        let engine = FakeBrowserEngine()
        let model = BrowserScreenModel(engine: engine, writer: BrowserTabWriter(repository: repository), shell: TitleRecorder().shell, makeTabID: { throw NoRandom() })
        await model.load()
        model.preparePage()

        model.closeTab(id: a)
        model.openTab()

        #expect(model.tabs.map(\.id) == [a])
        #expect(model.selectedTabID == a)
        #expect(engine.pages.first?.isClosed == false, "Its page stays")
        await model.flush()
        #expect(repository.stored.tabs.map(\.id) == [a])
    }

    @Test(.timeLimit(.minutes(1))) func theTabLimitStopsNewTabs() async throws {
        let model = await loadedModel(engine: FakeBrowserEngine(), tabLimit: 2)
        #expect(model.canOpenTab)
        model.openTab()
        #expect(model.tabs.count == 2)
        #expect(!model.canOpenTab)

        model.openTab()
        #expect(model.tabs.count == 2)
    }

    // MARK: Live pages and memory

    /// At most `liveLimit` tabs keep a page: showing another lets the least recently shown one go.
    @Test(.timeLimit(.minutes(1))) func theLiveLimitLetsTheLeastRecentlyShownPageGo() async throws {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs), liveLimit: 2)
        model.preparePage() // b
        model.selectTab(id: a)
        let pageB = try #require(livePage(engine, of:model, b))

        model.selectTab(id: c)

        #expect(pageB.calls.last == .close)
        #expect(model.tabs.filter { $0.page != nil }.map(\.id).sorted() == [a, c])
        model.selectTab(id: a) // still live: nothing is let go
        #expect(engine.pages.count == 3)
        #expect(model.tabs.filter { $0.page != nil }.map(\.id).sorted() == [a, c])
    }

    /// The least recently shown page goes before the new one is made, so there are never more than `liveLimit` web views,
    /// not even for a moment.
    @Test(.timeLimit(.minutes(1))) func neverMoreThanTheLiveLimitOfPagesAtOnce() async throws {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs), liveLimit: 2)
        model.preparePage()
        model.selectTab(id: a)
        model.selectTab(id: c)
        model.selectTab(id: b)

        #expect(engine.pages.count == 4)
        #expect(engine.mostOpenAtOnce == 2)
    }

    @Test(.timeLimit(.minutes(1))) func aMemoryWarningLetsEveryHiddenPageGoAndKeepsTheSelectedOne() async throws {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs))
        model.preparePage()
        model.selectTab(id: a)
        model.selectTab(id: c)

        model.releaseHiddenPages()
        model.releaseHiddenPages()

        #expect(model.tabs.filter { $0.page != nil }.map(\.id) == [c])
        #expect(engine.pages.filter { $0.isClosed }.count == 2)
        #expect(model.tabs.first { $0.id == a }?.displayTitle == "One", "A tab let go keeps what it showed")
    }

    /// A tab whose page was let go comes back with that page's history, not a fresh load of its address.
    @Test(.timeLimit(.minutes(1))) func aTabLetGoComesBackWithItsHistory() async throws {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs))
        model.preparePage()
        try #require(livePage(engine, of:model, b)).send(.stateChanged(BrowserPageState(url: one, title: "One again", canGoBack: true)))
        model.selectTab(id: a)
        model.releaseHiddenPages()

        model.selectTab(id: b)

        #expect(livePage(engine, of:model, b)?.calls == [.restore("history of \(one.absoluteString)")])
        #expect(model.addressDraft == one.absoluteString)
    }

    // MARK: Per-tab state and saving

    @Test(.timeLimit(.minutes(1))) func eachTabKeepsItsOwnFailure() async throws {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs))
        model.preparePage()
        try #require(livePage(engine, of:model, b)).send(.failed(.offline, failingURL: two))
        #expect(model.failure == .offline)

        model.selectTab(id: a)
        #expect(model.failure == nil)
        model.selectTab(id: b)
        #expect(model.failure == .offline)
        #expect(model.addressDraft == two.absoluteString)
    }

    /// A new address or title is saved, on any tab; loading progress and history flags are not.
    @Test(.timeLimit(.minutes(1))) func newAddressesAndTitlesAreSavedButProgressIsNot() async throws {
        let repository = try await openRepository(threeTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        model.selectTab(id: a)
        await model.flush()
        let savesBefore = repository.saves.count
        let hidden = try #require(livePage(engine, of:model, b))

        hidden.send(.stateChanged(BrowserPageState(url: two, title: "Two", isLoading: true, progress: 0.5)))
        hidden.send(.stateChanged(BrowserPageState(url: two, title: "Two", canGoBack: true)))
        await model.flush()
        #expect(repository.saves.count == savesBefore, "Nothing saved changed")

        hidden.send(.stateChanged(BrowserPageState(url: one, title: "Two")))
        hidden.send(.stateChanged(BrowserPageState(url: one, title: "One, from b")))
        await model.flush()
        #expect(repository.stored.tabs[1] == SavedTab(id: b, url: one, title: "One, from b"))
    }

    // MARK: What is saved comes from good page states only

    /// An offline relaunch: a restored tab's new web view fails its load and reports no address and no title. The tab must
    /// keep the address and title it was saved with, or the next save writes it blank.
    @Test(.timeLimit(.minutes(1))) func aRestoredTabWhoseLoadFailsKeepsItsSavedAddressAndTitle() async throws {
        let repository = try await openRepository(threeTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        let page = try #require(livePage(engine, of:model, b))

        page.send(.started)
        page.send(.stateChanged(BrowserPageState(url: nil, title: "")))
        page.send(.failed(.offline, failingURL: two))
        model.openTab() // any later change saves the whole list
        await model.flush()

        #expect(repository.stored.tabs[1] == SavedTab(id: b, url: two, title: "Two"))
        #expect(model.tabs[1].saved == SavedTab(id: b, url: two, title: "Two"))
    }

    /// A load cut short (a provisional navigation that fails) reports a blank state on a tab that was showing a page: the
    /// page it showed stays saved.
    @Test(.timeLimit(.minutes(1))) func aLoadCutShortDoesNotBlankTheSavedTab() async throws {
        let repository = try await openRepository(threeTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        let page = try #require(livePage(engine, of:model, b))
        page.send(.stateChanged(BrowserPageState(url: two, title: "Two")))

        page.send(.started)
        page.send(.stateChanged(BrowserPageState(url: nil, title: "", isLoading: true)))
        page.send(.failed(.cannotConnect, failingURL: three))
        await model.flush()

        #expect(repository.stored.tabs[1] == SavedTab(id: b, url: two, title: "Two"))
    }

    /// A new address is saved once its page has loaded, not while it is still loading (it may yet fail); its title, once
    /// it has one, follows.
    @Test(.timeLimit(.minutes(1))) func aNewAddressIsSavedOnceItsPageLoaded() async throws {
        let repository = try await openRepository(threeTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        let page = try #require(livePage(engine, of:model, b))

        page.send(.stateChanged(BrowserPageState(url: three, title: "", isLoading: true, progress: 0.3)))
        await model.flush()
        #expect(repository.stored.tabs[1] == SavedTab(id: b, url: two, title: "Two"), "Still loading: the last good page stays")

        page.send(.stateChanged(BrowserPageState(url: three, title: "")))
        page.send(.stateChanged(BrowserPageState(url: three, title: "Three, from b")))
        await model.flush()
        #expect(repository.stored.tabs[1] == SavedTab(id: b, url: three, title: "Three, from b"))
    }

    /// A tab let go after its page reported a blank state keeps its saved address, and comes back to it.
    @Test(.timeLimit(.minutes(1))) func aReleasedTabKeepsItsSavedAddressAndComesBackToIt() async throws {
        let repository = try await openRepository(threeTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        let page = try #require(livePage(engine, of:model, b))
        page.send(.stateChanged(BrowserPageState(url: nil, title: "")))
        model.selectTab(id: a)

        model.releaseHiddenPages()
        await model.flush()
        #expect(repository.stored.tabs[1] == SavedTab(id: b, url: two, title: "Two"))
        #expect(model.tabs[1].displayTitle == "Two")

        model.selectTab(id: b)
        #expect(livePage(engine, of: model, b)?.calls == [.load(two)], "No history to give back: its saved address loads")
    }

    // MARK: Recents title

    @Test(.timeLimit(.minutes(1))) func theRecentsTitleFollowsTheSelectedTab() async throws {
        let recorder = TitleRecorder()
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs), shell: recorder.shell)
        #expect(recorder.titles == ["Two"])

        model.selectTab(id: c)
        #expect(recorder.titles.last == "Three")
        model.preparePage()
        let shown = try #require(livePage(engine, of:model, c))
        shown.send(.stateChanged(BrowserPageState(url: URL(string: "https://example.com/x")!, title: "  ")))
        #expect(recorder.titles.last == "example.com", "No title: the host")
        shown.send(.stateChanged(BrowserPageState(url: two, title: String(repeating: "t", count: 300))))
        #expect(recorder.titles.last == String(repeating: "t", count: BrowserScreenModel.maxActivityTitleLength))
        let count = recorder.titles.count
        shown.send(.stateChanged(BrowserPageState(url: two, title: String(repeating: "t", count: 300), isLoading: true)))
        #expect(recorder.titles.count == count, "The same title isn't sent again")

        model.openTab()
        #expect(recorder.titles.last == BrowserTab.newTabTitle)
    }

    @Test(.timeLimit(.minutes(1))) func aClosedModelNeverSetsTheTitle() async throws {
        let recorder = TitleRecorder()
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs), shell: recorder.shell)
        model.preparePage()
        let shown = try #require(livePage(engine, of:model, b))
        let count = recorder.titles.count

        model.close()
        shown.send(.stateChanged(BrowserPageState(url: one, title: "Late")))
        model.selectTab(id: a)

        #expect(recorder.titles.count == count)
    }

    // MARK: A replaced model can't overwrite the tabs

    /// A new session's model loads while the model it replaced still has a live page (its `willDrop` runs later). A
    /// title arriving on that old page must not save the old list over the new model's, nor become the Recents title.
    @Test(.timeLimit(.minutes(1))) func aRetiredModelsLateEventDoesNotOverwriteTheNewModelsTabs() async throws {
        let repository = try await openRepository(threeTabs)
        let writer = BrowserTabWriter(repository: repository)
        let recorder = TitleRecorder()
        let engine = FakeBrowserEngine()
        let old = await loadedModel(engine: engine, repository: repository, writer: writer, shell: recorder.shell)
        old.preparePage()
        let oldPage = try #require(livePage(engine, of:old, b))

        let new = await loadedModel(engine: engine, repository: repository, writer: writer, shell: recorder.shell)
        new.openTab()
        await new.flush()
        let titles = recorder.titles
        oldPage.send(.stateChanged(BrowserPageState(url: two, title: "Late title on the old page")))
        await old.flush()

        #expect(repository.stored.tabs.count == 4, "The new model's tab is still saved")
        #expect(repository.stored == SavedTabs(tabs: new.tabs.map(\.saved), selectedID: new.selectedTabID))
        #expect(recorder.titles == titles, "The old page's title isn't the session's")
    }

    /// ISA-86: the same with the old model's tab sent home late (its Back after the new model loaded): no save of the old
    /// list, and no "New Tab" title for the session.
    @Test(.timeLimit(.minutes(1))) func aRetiredModelsTabSentHomeDoesNotOverwriteTheNewModelsTabs() async throws {
        let repository = try await openRepository(threeTabs)
        let writer = BrowserTabWriter(repository: repository)
        let recorder = TitleRecorder()
        let engine = FakeBrowserEngine()
        let old = await loadedModel(engine: engine, repository: repository, writer: writer, shell: recorder.shell)
        old.preparePage()

        let new = await loadedModel(engine: engine, repository: repository, writer: writer, shell: recorder.shell)
        new.openTab()
        await new.flush()
        let titles = recorder.titles
        old.goBack()
        await old.flush()

        #expect(old.isAtHome)
        #expect(repository.stored == SavedTabs(tabs: new.tabs.map(\.saved), selectedID: new.selectedTabID))
        #expect(repository.stored.tabs[1] == SavedTab(id: b, url: two, title: "Two"), "The old model's home tab isn't saved")
        #expect(recorder.titles == titles)
    }

    // MARK: Closing

    @Test(.timeLimit(.minutes(1))) func closeLetsEveryPageGoAndKeepsTheSavedTabs() async throws {
        let repository = try await openRepository(threeTabs)
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: repository)
        model.preparePage()
        model.selectTab(id: a)
        await model.flush()
        let saved = repository.stored

        model.close()
        model.close()
        model.openTab()
        model.closeTab(id: a)
        await model.flush()

        #expect(engine.pages.count == 2)
        #expect(engine.pages.allSatisfy { $0.isClosed })
        #expect(engine.pages.allSatisfy { $0.calls.filter { $0 == .close }.count == 1 })
        #expect(repository.stored == saved)
    }
}
