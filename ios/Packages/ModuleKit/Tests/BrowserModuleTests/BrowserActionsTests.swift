import CoreGraphics
import Foundation
import ImageIO
import Testing
import ModuleKit
@testable import ModuleHost
import BrowserContracts
@testable import BrowserModule

/// The Browser's side of the agent's capabilities (ISA-106), called through the shell's real capability router: which tab
/// each works on, what the shell is asked to show, how it waits for the page, and what each refuses. The scripts
/// themselves run in a real page in `BrowserPageScriptTests`.
@MainActor struct BrowserActionsTests {
    private let a = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
    private let b = "01J9ZQ3M6V8X0B2C4D5E6F7G8B"
    private let c = "01J9ZQ3M6V8X0B2C4D5E6F7G8C"
    private let gone = "01J9ZQ3M6V8X0B2C4D5E6F7G8Z"
    private let one = URL(string: "https://example.com/one")!
    private let two = URL(string: "https://example.com/two")!
    private let next = URL(string: "https://example.com/next")!
    /// Tabs one (selected), two, and one on the home screen.
    private var threeTabs: SavedTabs {
        SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One"), SavedTab(id: b, url: two, title: "Two"), SavedTab(id: c, url: nil, title: "")], selectedID: a)
    }

    @MainActor private final class Started {
        let services: TestServices
        let module: BrowserModule
        let engine = FakeBrowserEngine()
        let repository: InMemoryBrowserTabRepository
        let caller: RunCapabilityBus
        let shows = BrowserOpenURLTests.ShowRecorder()

        init(saved: SavedTabs, tabLimit: Int = BrowserScreenModel.defaultTabLimit, limits: BrowserActions.Limits, page: @escaping (FakeBrowserPage) -> Void) async throws {
            services = try TestServices()
            repository = InMemoryBrowserTabRepository(saved)
            engine.onMake = page
            let router = CapabilityRouter()
            module = BrowserModule(
                context: services.context(shell: shows.shell, capabilities: RunCapabilityBus(router: router, run: ModuleRun(moduleID: BrowserModule.descriptor.id))),
                engine: engine, repository: repository, tabLimit: tabLimit, actionLimits: limits
            )
            caller = RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("test.caller")))
            try await module.start()
        }

        /// The screen as the shell builds it, its tabs read and the selected one shown.
        func openScreen() async -> BrowserScreenModel {
            let model = module.screen.model(for: ModuleSession(id: "S1"))
            await model.load()
            model.preparePage()
            return model
        }

        func perform<A: ModuleAction>(_ action: A.Type, _ input: A.Input) async throws -> A.Output { try await caller.perform(action, input: input) }
    }

    private static let quick = BrowserActions.Limits(load: .milliseconds(80), onScreen: .milliseconds(80), settle: .milliseconds(40), answer: .milliseconds(80), poll: .milliseconds(2))
    /// For a test whose waits must end by what happens, not by the limit.
    private static let patient = BrowserActions.Limits(load: .seconds(30), onScreen: .seconds(30), settle: .milliseconds(40), answer: .seconds(30), poll: .milliseconds(2))

    private func started(
        _ saved: SavedTabs? = nil, tabLimit: Int = BrowserScreenModel.defaultTabLimit, limits: BrowserActions.Limits = quick,
        page: @escaping (FakeBrowserPage) -> Void = { $0.loadsAtOnce = true }
    ) async throws -> Started {
        try await Started(saved: saved ?? threeTabs, tabLimit: tabLimit, limits: limits, page: page)
    }

    private static let contents = #"{"url":"https://example.com/one","title":"One","text":"Hello","textTruncated":false,"elements":[{"ref":1,"kind":"link","label":"Next","href":"https://example.com/next"}]}"#

    private func answering(_ json: String) -> (FakeBrowserPage) -> Void {
        { page in
            page.loadsAtOnce = true
            page.onScript = { _ in json }
        }
    }

    // MARK: ListTabs

    @Test(.timeLimit(.minutes(1))) func listTabsShowsNothingAndNamesTheSelectedTab() async throws {
        let browser = try await started()
        let model = await browser.openScreen()
        model.selectTab(id: b)

        let tabs = try await browser.perform(ListTabs.self, ListTabs.Input()).tabs

        #expect(tabs == [
            ListTabs.Tab(tabID: a, title: "Title of one", url: one, selected: false),
            ListTabs.Tab(tabID: b, title: "Title of two", url: two, selected: true),
            ListTabs.Tab(tabID: c, title: "New Tab", url: nil, selected: false),
        ])
        #expect(browser.shows.shown.isEmpty)
        await browser.module.stop()
    }

    /// No screen was built in this run: the saved tabs answer, and no model or page is made for it.
    @Test(.timeLimit(.minutes(1))) func listTabsBeforeTheScreenReadsTheSavedTabs() async throws {
        let browser = try await started()
        let tabs = try await browser.perform(ListTabs.self, ListTabs.Input()).tabs
        #expect(tabs.map(\.tabID) == [a, b, c])
        #expect(tabs.map(\.title) == ["One", "Two", "New Tab"])
        #expect(tabs.map(\.selected) == [true, false, false])
        #expect(browser.module.screen.current == nil)
        #expect(browser.engine.pages.isEmpty)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func unreadableTabsAreSaidToBeSo() async throws {
        let browser = try await started()
        browser.repository.failLoads()
        await #expect(throws: BrowserActionFailure.tabsUnreadable) { try await browser.perform(ListTabs.self, ListTabs.Input()) }
        await #expect(throws: BrowserActionFailure.tabsUnreadable) { try await browser.perform(ReadPage.self, ReadPage.Input()) }
        #expect(browser.shows.shown.isEmpty)
        await browser.module.stop()
    }

    // MARK: Search

    @Test(.timeLimit(.minutes(1))) func searchOpensANewSelectedTabWithTheEngineFromSettings() async throws {
        let browser = try await started()
        try await browser.module.context.settings.set(BrowserSettings.Value(searchEngine: .ecosia), for: BrowserSettings.self)
        #expect(await eventually { browser.module.searchEngine.current == .ecosia })

        let output = try await browser.perform(SearchWeb.self, SearchWeb.Input(query: " swift & c++ "))

        #expect(output.url.absoluteString == "https://www.ecosia.org/search?q=swift%20%26%20c%2B%2B")
        let model = try #require(browser.module.screen.current)
        #expect(model.selectedTabID == output.tabID)
        #expect(model.tabs.count == 4)
        #expect(browser.engine.pages.last?.calls == [.load(output.url)])
        #expect(browser.shows.shown == ["tab:\(output.tabID)"])
        await browser.module.stop()
    }

    /// The address field would open it; the agent asked for a search.
    @Test(.timeLimit(.minutes(1))) func aQueryThatLooksLikeAnAddressIsStillSearched() async throws {
        let browser = try await started()
        let output = try await browser.perform(SearchWeb.self, SearchWeb.Input(query: "example.com"))
        #expect(output.url.absoluteString == "https://duckduckgo.com/?q=example.com")
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func searchRefusesBadQueriesAndAFullListBeforeShowing() async throws {
        let browser = try await started(tabLimit: 3)
        _ = await browser.openScreen()
        await #expect(throws: BrowserActionFailure.emptyQuery) { try await browser.perform(SearchWeb.self, SearchWeb.Input(query: " ")) }
        await #expect(throws: BrowserActionFailure.tabLimitReached) { try await browser.perform(SearchWeb.self, SearchWeb.Input(query: "a")) }
        #expect(browser.shows.shown.isEmpty)
        await browser.module.stop()
    }

    // MARK: Which tab, and showing it

    @Test(.timeLimit(.minutes(1))) func anOmittedTabIsTheSelectedOneAndIsBroughtForward() async throws {
        let browser = try await started(page: answering(Self.contents))
        let model = await browser.openScreen()
        model.showTabs()

        let output = try await browser.perform(ReadPage.self, ReadPage.Input())

        #expect(output.tabID == a)
        #expect(browser.shows.shown == ["tab:\(a)"])
        #expect(!model.showingTabs)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func anotherTabIsSelectedAndItsPageMade() async throws {
        let browser = try await started(page: answering(Self.contents))
        let model = await browser.openScreen()

        let output = try await browser.perform(ReadPage.self, ReadPage.Input(tabID: b.lowercased()))

        #expect(output.tabID == b, "An ID in another case names the same tab")
        #expect(browser.shows.shown == ["tab:\(b)"])
        #expect(model.selectedTabID == b)
        #expect(browser.engine.pages.count == 2)
        #expect(browser.engine.pages.last?.calls.first == .load(two))
        #expect(browser.engine.pages.last?.scripts.count == 1)
        await browser.module.stop()
    }

    /// The Browser hasn't been opened in this run: the shell's session gets its model, tabs and page as the screen would.
    @Test(.timeLimit(.minutes(1))) func anActionWorksBeforeTheScreenWasEverBuilt() async throws {
        let browser = try await started(page: answering(Self.contents))
        let output = try await browser.perform(ReadPage.self, ReadPage.Input())
        #expect(output.tabID == a)
        #expect(browser.shows.shown == ["tab:\(a)"])
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func anUnknownTabOrOneAtHomeIsRefusedBeforeShowing() async throws {
        let browser = try await started()
        for opened in [false, true] {
            if opened { _ = await browser.openScreen() }
            for id in [gone, "nonsense", ""] {
                await #expect(throws: BrowserActionFailure.noSuchTab) { try await browser.perform(ReadPage.self, ReadPage.Input(tabID: id)) }
                await #expect(throws: BrowserActionFailure.noSuchTab) { try await browser.perform(NavigateTab.self, NavigateTab.Input(tabID: id, url: next)) }
            }
            await #expect(throws: BrowserActionFailure.noPageOpen) { try await browser.perform(ReadPage.self, ReadPage.Input(tabID: c)) }
            await #expect(throws: BrowserActionFailure.noPageOpen) { try await browser.perform(GoBack.self, GoBack.Input(tabID: c)) }
            await #expect(throws: BrowserActionFailure.noPageOpen) { try await browser.perform(ScreenshotPage.self, ScreenshotPage.Input(tabID: c)) }
        }
        #expect(browser.shows.shown.isEmpty)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func badInputIsRefusedBeforeShowing() async throws {
        let browser = try await started()
        await #expect(throws: BrowserActionFailure.unsupportedURL) { try await browser.perform(NavigateTab.self, NavigateTab.Input(url: URL(string: "javascript:alert(1)")!)) }
        await #expect(throws: BrowserActionFailure.maxTextLengthOutOfRange) { try await browser.perform(ReadPage.self, ReadPage.Input(maxTextLength: 0)) }
        await #expect(throws: BrowserActionFailure.widthOutOfRange) { try await browser.perform(ScreenshotPage.self, ScreenshotPage.Input(width: 5_000)) }
        await #expect(throws: BrowserActionFailure.needsExactlyOneTarget) { try await browser.perform(ClickElement.self, ClickElement.Input()) }
        await #expect(throws: BrowserActionFailure.needsExactlyOneTarget) { try await browser.perform(TypeText.self, TypeText.Input(text: "x")) }
        #expect(browser.shows.shown.isEmpty)
        #expect(browser.engine.pages.isEmpty)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aShellThatCannotShowTheBrowserMakesItUnavailable() async throws {
        let browser = try await started()
        browser.shows.refuses = true
        await #expect(throws: CapabilityError.unavailable(ReadPage.id)) { try await browser.perform(ReadPage.self, ReadPage.Input()) }
        await #expect(throws: CapabilityError.unavailable(SearchWeb.id)) { try await browser.perform(SearchWeb.self, SearchWeb.Input(query: "a")) }
        await browser.module.stop()
    }

    /// A handler can arrive just after `stop()`.
    @Test(.timeLimit(.minutes(1))) func aCallReachingAStoppedBrowserIsUnavailable() async throws {
        let browser = try await started()
        browser.shows.refuses = true
        await browser.module.stop()
        await #expect(throws: CapabilityError.unavailable(ListTabs.id)) { try await browser.module.actions.listTabs(ListTabs.Input()) }
        await #expect(throws: CapabilityError.unavailable(ClickElement.id)) { try await browser.module.actions.click(ClickElement.Input(ref: 1)) }
        #expect(browser.module.screen.current == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aStopPartwayEndsTheActionAsUnavailable() async throws {
        let browser = try await started(limits: Self.patient, page: { _ in })
        let reading = Task { try await browser.perform(ReadPage.self, ReadPage.Input()) }
        #expect(await eventually { browser.engine.pages.count == 1 })
        await browser.module.stop()
        await #expect(throws: CapabilityError.unavailable(ReadPage.id)) { try await reading.value }
    }

    /// Each needs its own tab on screen, so the second waits for the first to end.
    @Test(.timeLimit(.minutes(1))) func actionsRunOneAtATime() async throws {
        let hold = Gate()
        let browser = try await started(limits: Self.patient, page: { page in
            page.loadsAtOnce = true
            page.onScript = { _ in await hold.wait(); return Self.contents }
        })
        let first = Task { try await browser.perform(ReadPage.self, ReadPage.Input(tabID: a)) }
        #expect(await eventually { browser.engine.pages.first?.scripts.count == 1 })
        let second = Task { try await browser.perform(ReadPage.self, ReadPage.Input(tabID: b)) }
        for _ in 0..<50 { await Task.yield() }
        #expect(browser.shows.shown == ["tab:\(a)"])
        hold.open()
        #expect(try await first.value.tabID == a)
        #expect(try await second.value.tabID == b)
        #expect(browser.shows.shown == ["tab:\(a)", "tab:\(b)"])
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func anActionCancelledWhileWaitingItsTurnShowsNothing() async throws {
        let hold = Gate()
        let browser = try await started(limits: Self.patient, page: { page in
            page.loadsAtOnce = true
            page.onScript = { _ in await hold.wait(); return Self.contents }
        })
        let first = Task { try await browser.perform(ReadPage.self, ReadPage.Input(tabID: a)) }
        #expect(await eventually { browser.engine.pages.first?.scripts.count == 1 })
        let second = Task { try await browser.perform(ReadPage.self, ReadPage.Input(tabID: b)) }
        for _ in 0..<50 { await Task.yield() }
        second.cancel()
        hold.open()

        _ = try await first.value
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(browser.shows.shown == ["tab:\(a)"])
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aLaterOpeningKeepsTheScreenFromAnEarlierAction() async throws {
        let browser = try await started(page: answering(Self.contents))
        let model = await browser.openScreen()
        await model.follow(destination: BrowserDestination.make(tabID: b), opening: 100)

        // The recorder hands this action opening 1, older than the one followed. Only the selection matters here.
        _ = try? await browser.perform(ReadPage.self, ReadPage.Input(tabID: a))

        #expect(model.selectedTabID == b)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aStopWhileAScriptRunsMakesTheActionUnavailable() async throws {
        let hold = Gate()
        let browser = try await started(limits: Self.patient, page: { page in
            page.loadsAtOnce = true
            page.onScript = { _ in await hold.wait(); throw BrowserPageError.closed }
        })
        let reading = Task { try await browser.perform(ReadPage.self, ReadPage.Input()) }
        #expect(await eventually { browser.engine.pages.first?.scripts.count == 1 })
        await browser.module.stop()
        hold.open()
        await #expect(throws: CapabilityError.unavailable(ReadPage.id)) { try await reading.value }
    }

    // MARK: Waiting for the page

    @Test(.timeLimit(.minutes(1))) func anActionWaitsForALoadInProgress() async throws {
        let browser = try await started(limits: Self.patient, page: { $0.onScript = { _ in Self.contents } })
        let reading = Task { try await browser.perform(ReadPage.self, ReadPage.Input()) }
        #expect(await eventually { browser.engine.pages.count == 1 })
        let page = browser.engine.pages[0]
        page.send(.started)
        page.send(.stateChanged(BrowserPageState(url: one, isLoading: true)))
        try await Task.sleep(for: .milliseconds(20))
        #expect(page.scripts.isEmpty)
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        #expect(try await reading.value.text == "Hello")
        await browser.module.stop()
    }

    /// A page that never finishes (an ad, a stream) is read once its own document is there, not while the one before is.
    @Test(.timeLimit(.minutes(1))) func aPageStillLoadingAtTheLimitIsUsedOnceItsDocumentIsThere() async throws {
        for (document, isUsed) in [(#"{"url":"https://example.com/one","hasBody":true}"#, true), (#"{"url":"https://example.com/one","hasBody":false}"#, false), (#"{"url":"about:blank","hasBody":true}"#, false)] {
            let browser = try await started(page: { [one] page in
                page.state = BrowserPageState(url: one, isLoading: true)
                page.onScript = { $0 == BrowserPageScript.progress ? document : Self.contents }
            })
            if isUsed {
                #expect(try await browser.perform(ReadPage.self, ReadPage.Input()).text == "Hello")
            } else {
                await #expect(throws: BrowserActionFailure.pageNotLoaded) { try await browser.perform(ReadPage.self, ReadPage.Input()) }
            }
            await browser.module.stop()
        }
    }

    @Test(.timeLimit(.minutes(1))) func aPageThatFailedToLoadIsNotActedOn() async throws {
        let browser = try await started(page: { _ in })
        _ = await browser.openScreen()
        browser.engine.pages[0].send(.failed(.offline, failingURL: one))
        await #expect(throws: BrowserActionFailure.pageNotLoaded) { try await browser.perform(ClickElement.self, ClickElement.Input(ref: 1)) }
        #expect(browser.engine.pages[0].scripts.isEmpty)
        await browser.module.stop()
    }

    /// The lock takes the shell off screen: nothing is read or done on a page the user can't see.
    @Test(.timeLimit(.minutes(1))) func aPageThatNeverComesOnScreenIsNotActedOn() async throws {
        let browser = try await started(page: { page in
            page.loadsAtOnce = true
            page.isOnScreen = false
        })
        await #expect(throws: BrowserActionFailure.pageNotOnScreen) { try await browser.perform(ReadPage.self, ReadPage.Input()) }
        #expect(browser.engine.pages[0].scripts.isEmpty)
        await browser.module.stop()
    }

    /// Back from the background, the page shows for a moment before the PIN gate covers it.
    @Test(.timeLimit(.minutes(1))) func aPageOnScreenForAMomentIsNotActedOn() async throws {
        let browser = try await started(page: { page in
            page.loadsAtOnce = true
            page.firstLooks = [false, true]
            page.isOnScreen = false
        })
        await #expect(throws: BrowserActionFailure.pageNotOnScreen) { try await browser.perform(ReadPage.self, ReadPage.Input()) }
        #expect(browser.engine.pages[0].scripts.isEmpty)
        await browser.module.stop()
    }

    /// A lock, or the user going elsewhere, while the action waits for the load.
    @Test(.timeLimit(.minutes(1))) func aPageThatLeavesTheScreenWhileItLoadsIsNotActedOn() async throws {
        var limits = Self.patient
        limits.onScreen = .milliseconds(80)
        let browser = try await started(limits: limits, page: { page in page.onScript = { _ in Self.contents } })
        let reading = Task { try await browser.perform(ReadPage.self, ReadPage.Input()) }
        #expect(await eventually { browser.engine.pages.first?.calls.contains(.load(one)) == true })
        let page = browser.engine.pages[0]
        page.send(.stateChanged(BrowserPageState(url: one, isLoading: true)))
        try await Task.sleep(for: .milliseconds(20))

        page.isOnScreen = false
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))

        await #expect(throws: BrowserActionFailure.pageNotOnScreen) { try await reading.value }
        #expect(page.scripts.isEmpty)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aPageThatLeavesTheScreenAtTheLoadLimitIsNotActedOn() async throws {
        let browser = try await started(page: { page in
            page.onScript = { [unowned page] _ in
                page.isOnScreen = false
                return #"{"url":"https://example.com/one","hasBody":true}"#
            }
        })
        _ = await browser.openScreen()
        let page = browser.engine.pages[0]
        page.send(.stateChanged(BrowserPageState(url: one, isLoading: true)))

        await #expect(throws: BrowserActionFailure.pageNotOnScreen) { try await browser.perform(ClickElement.self, ClickElement.Input(ref: 1)) }
        #expect(page.scripts.map(\.body) == [BrowserPageScript.progress])
        await browser.module.stop()
    }

    // MARK: Navigate and go back

    /// Behind the lock nothing loads, and a tab at the home screen goes back there.
    @Test(.timeLimit(.minutes(1))) func navigateDoesNothingOffScreen() async throws {
        let browser = try await started(page: { page in
            page.loadsAtOnce = true
            page.isOnScreen = false
        })
        for id in [a, c] {
            await #expect(throws: BrowserActionFailure.pageNotOnScreen) { try await browser.perform(NavigateTab.self, NavigateTab.Input(tabID: id, url: next)) }
        }
        #expect(!browser.engine.pages.flatMap(\.calls).contains(.load(next)))
        #expect(browser.module.screen.current?.isAtHome == true)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func navigateLoadsInTheGivenTab() async throws {
        let browser = try await started()
        let model = await browser.openScreen()

        let page = try await browser.perform(NavigateTab.self, NavigateTab.Input(tabID: b, url: next))

        #expect(page == PageSummary(tabID: b, url: next, title: "Title of next"))
        #expect(model.selectedTabID == b)
        #expect(model.tabs.count == 3)
        #expect(model.addressDraft == next.absoluteString)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func navigateLeavesTheHomeScreen() async throws {
        let browser = try await started()
        let page = try await browser.perform(NavigateTab.self, NavigateTab.Input(tabID: c, url: next))
        #expect(page.url == next)
        #expect(browser.module.screen.current?.isAtHome == false)
        await browser.module.stop()
    }

    /// A first run has no saved tab to name; the screen makes one.
    @Test(.timeLimit(.minutes(1))) func navigateWorksOnAFirstRun() async throws {
        let browser = try await started(.empty)
        await #expect(throws: BrowserActionFailure.noPageOpen) { try await browser.perform(ReadPage.self, ReadPage.Input()) }
        #expect(browser.shows.shown.isEmpty)
        let page = try await browser.perform(NavigateTab.self, NavigateTab.Input(url: next))
        #expect(page.url == next)
        #expect(page.tabID == browser.module.screen.current?.selectedTabID)
        #expect(browser.shows.shown == [nil])
        await browser.module.stop()
    }

    /// The load that navigate replaces ends first, before the new one begins.
    @Test(.timeLimit(.minutes(1))) func theEndOfTheLoadNavigateReplacesIsNotItsOwn() async throws {
        var limits = Self.patient
        limits.settle = .seconds(30)
        let browser = try await started(limits: limits, page: { page in
            page.hasHistory = true
            page.state = BrowserPageState(url: URL(string: "https://example.com/one"), isLoading: true)
        })
        let navigating = Task { try await browser.perform(NavigateTab.self, NavigateTab.Input(url: next)) }
        #expect(await eventually { browser.engine.pages.first?.calls.contains(.load(next)) == true })
        let page = browser.engine.pages[0]
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        try await Task.sleep(for: .milliseconds(30))
        page.send(.started)
        page.send(.stateChanged(BrowserPageState(url: next, isLoading: true)))
        page.send(.stateChanged(BrowserPageState(url: next, title: "Next")))
        #expect(try await navigating.value == PageSummary(tabID: a, url: next, title: "Next"))
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aNavigationThatFailsIsPageNotLoaded() async throws {
        let browser = try await started(limits: Self.patient, page: { _ in })
        let navigating = Task { try await browser.perform(NavigateTab.self, NavigateTab.Input(url: next)) }
        #expect(await eventually { browser.engine.pages.first?.calls.contains(.load(next)) == true })
        browser.engine.pages[0].send(.started)
        browser.engine.pages[0].send(.failed(.hostNotFound, failingURL: next))
        await #expect(throws: BrowserActionFailure.pageNotLoaded) { try await navigating.value }
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func goBackReturnsToThePageBeforeAndStopsAtTheFirst() async throws {
        let browser = try await started()
        _ = try await browser.perform(NavigateTab.self, NavigateTab.Input(url: next))

        #expect(try await browser.perform(GoBack.self, GoBack.Input()) == PageSummary(tabID: a, url: one, title: "Title of one"))
        await #expect(throws: BrowserActionFailure.nothingToGoBackTo) { try await browser.perform(GoBack.self, GoBack.Input()) }
        #expect(browser.module.screen.current?.isAtHome == false)
        await browser.module.stop()
    }

    /// The failed page never came, so Back leaves the one still there, as the user's own Back does.
    @Test(.timeLimit(.minutes(1))) func goBackWorksAfterANavigationThatFailed() async throws {
        let browser = try await started()
        _ = try await browser.perform(NavigateTab.self, NavigateTab.Input(url: next))
        browser.engine.pages[0].send(.started)
        browser.engine.pages[0].send(.failed(.hostNotFound, failingURL: two))

        #expect(try await browser.perform(GoBack.self, GoBack.Input()).url == one)
        await browser.module.stop()
    }

    /// WebKit starts no navigation for a history entry of the same document, so nothing else drops the failure.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func backWithinADocumentDropsAnEarlierFailure(byAgent: Bool) async throws {
        let browser = try await started()
        _ = try await browser.perform(NavigateTab.self, NavigateTab.Input(url: next))
        let page = browser.engine.pages[0]
        page.send(.started)
        page.send(.failed(.hostNotFound, failingURL: two))
        page.loadsAtOnce = false

        let model = try #require(browser.module.screen.current)
        if byAgent { _ = try await browser.perform(GoBack.self, GoBack.Input()) } else { model.goBack() }
        #expect(page.calls.last == .goBack)
        #expect(model.failure == nil)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func forwardWithinADocumentDropsAnEarlierFailure() async throws {
        let browser = try await started()
        let model = await browser.openScreen()
        let page = browser.engine.pages[0]
        page.send(.stateChanged(BrowserPageState(url: one, canGoForward: true)))
        page.send(.failed(.hostNotFound, failingURL: two))

        model.goForward()
        #expect(page.calls.last == .goForward)
        #expect(model.failure == nil)
        await browser.module.stop()
    }

    /// A tab not shown since the relaunch: replacing its saved page before that arrives would leave nothing to go back to.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func navigateLetsATabsFirstPageArriveOrFailFirst(arrives: Bool) async throws {
        let browser = try await started(limits: Self.patient, page: { $0.state = BrowserPageState(isLoading: true) })
        let navigating = Task { try await browser.perform(NavigateTab.self, NavigateTab.Input(tabID: b, url: next)) }
        #expect(await eventually { browser.engine.pages.first?.calls.contains(.load(two)) == true })
        let page = browser.engine.pages[0]
        page.send(.started)
        page.send(.stateChanged(BrowserPageState(url: two, isLoading: true)))
        try await Task.sleep(for: .milliseconds(20))
        #expect(page.calls == [.load(two)])

        // It arrived, though the rest of it still loads.
        if arrives { page.hasHistory = true } else { page.send(.failed(.offline, failingURL: two)) }
        #expect(await eventually { page.calls.contains(.load(next)) })
        page.send(.started)
        page.send(.stateChanged(BrowserPageState(url: next, title: "Next")))
        #expect(try await navigating.value.url == next)
        await browser.module.stop()
    }

    // MARK: Read, screenshot, click, type

    @Test(.timeLimit(.minutes(1))) func readPageAnswersWithWhatTheScriptFound() async throws {
        let browser = try await started(page: answering(Self.contents))
        let output = try await browser.perform(ReadPage.self, ReadPage.Input())
        #expect(output == ReadPage.Output(
            tabID: a, url: one, title: "One", text: "Hello", textTruncated: false,
            elements: [ReadPage.Element(ref: 1, kind: .link, label: "Next", href: next.absoluteString)]
        ))
        _ = try await browser.perform(ReadPage.self, ReadPage.Input(maxTextLength: 9))
        #expect(browser.engine.pages[0].scripts.map { $0.arguments["maxTextLength"] as? Int } == [20_000, 9])
        #expect(browser.engine.pages[0].scripts.map { $0.arguments["maxElements"] as? Int } == [300, 300])
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aClickNamesItsTabsLatestRead() async throws {
        let browser = try await started(page: answering(Self.contents))
        for id in [a, b, a] { _ = try await browser.perform(ReadPage.self, ReadPage.Input(tabID: id)) }
        for page in browser.engine.pages { page.onScript = { _ in "{}" } }
        for id in [a, b] { _ = try await browser.perform(ClickElement.self, ClickElement.Input(tabID: id, ref: 1)) }
        #expect(browser.engine.pages.map { $0.scripts.map { $0.arguments["readID"] as? Int } } == [[1, 2, 2], [1, 1]])
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aScriptThatThrowsHangsOrAnswersNonsenseIsScriptFailed() async throws {
        let answers: [() async throws -> String] = [
            { throw BrowserPageError.closed },
            { "not JSON" },
            { try await Task.sleep(for: .seconds(3_600)); return "" },
        ]
        for answer in answers {
            let browser = try await started(page: { page in
                page.loadsAtOnce = true
                page.onScript = { _ in try await answer() }
            })
            await #expect(throws: BrowserActionFailure.scriptFailed) { try await browser.perform(ReadPage.self, ReadPage.Input()) }
            // A hung page doesn't hold up what comes after.
            browser.engine.pages[0].onScript = { _ in Self.contents }
            #expect(try await browser.perform(ReadPage.self, ReadPage.Input()).text == "Hello")
            await browser.module.stop()
        }
    }

    @Test(.timeLimit(.minutes(1))) func aScreenshotIsAJPEGAsWideAsAskedFor() async throws {
        let picture = try #require(Self.picture(width: 1_206, height: 2_622))
        let browser = try await started(page: { page in
            page.loadsAtOnce = true
            page.onSnapshot = { picture }
        })
        let output = try await browser.perform(ScreenshotPage.self, ScreenshotPage.Input())
        #expect(output.mimeType == "image/jpeg")
        #expect(output.width == 750)
        #expect(output.height == 1_631)
        #expect(output.url == one)
        #expect(output.title == "Title of one")
        let source = try #require(CGImageSourceCreateWithData(output.data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.jpeg")
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 750)
        #expect(decoded.height == 1_631)
        #expect(try await browser.perform(ScreenshotPage.self, ScreenshotPage.Input(width: 1_600)).width == 1_600)
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func noPictureIsSnapshotFailed() async throws {
        let browser = try await started()
        await #expect(throws: BrowserActionFailure.snapshotFailed) { try await browser.perform(ScreenshotPage.self, ScreenshotPage.Input()) }
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aClickThatLeadsToAnotherPageAnswersWithThatPage() async throws {
        let browser = try await started(limits: Self.patient, page: answering("{}"))
        _ = await browser.openScreen()
        let page = browser.engine.pages[0]
        page.onScript = { [next] _ in
            // The new page starts to load a moment after the click, as in WebKit.
            Task { @MainActor in
                page.send(.started)
                page.send(.stateChanged(BrowserPageState(url: next, isLoading: true)))
                try? await Task.sleep(for: .milliseconds(60))
                page.send(.stateChanged(BrowserPageState(url: next, title: "Next")))
            }
            return "{}"
        }
        #expect(try await browser.perform(ClickElement.self, ClickElement.Input(text: "Next")) == PageSummary(tabID: a, url: next, title: "Next"))
        #expect(page.scripts.last?.body == BrowserPageScript.click)
        #expect(page.scripts.last?.arguments["target"] as? [String: String] == ["text": "Next"])
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aClickThatStaysOnThePageAnswersWithIt() async throws {
        let browser = try await started(page: answering("{}"))
        #expect(try await browser.perform(ClickElement.self, ClickElement.Input(ref: 4)) == PageSummary(tabID: a, url: one, title: "Title of one"))
        #expect(browser.engine.pages[0].scripts.last?.arguments["target"] as? [String: Int] == ["ref": 4])
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func typeTextPassesTheTextAndSubmit() async throws {
        let browser = try await started(page: answering("{}"))
        #expect(try await browser.perform(TypeText.self, TypeText.Input(selector: "#q", text: "hi", submit: true)).tabID == a)
        _ = try await browser.perform(TypeText.self, TypeText.Input(ref: 2, text: ""))
        let scripts = browser.engine.pages[0].scripts
        #expect(scripts.allSatisfy { $0.body == BrowserPageScript.type })
        #expect(scripts.map { $0.arguments["text"] as? String } == ["hi", ""])
        #expect(scripts.map { $0.arguments["submit"] as? Bool } == [true, false])
        #expect(scripts[0].arguments["target"] as? [String: String] == ["selector": "#q"])
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func theScriptsRefusalsKeepTheirNames() async throws {
        for failure in [BrowserActionFailure.noSuchElement, .invalidSelector, .elementDisabled, .elementNotEditable, .noSuchOption, .textNotAccepted] {
            let browser = try await started(page: answering(#"{"failure":"\#(failure)"}"#))
            await #expect(throws: failure) { try await browser.perform(TypeText.self, TypeText.Input(ref: 1, text: "x")) }
            await browser.module.stop()
        }
    }

    private static func picture(width: Int, height: Int) -> CGImage? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }
}
