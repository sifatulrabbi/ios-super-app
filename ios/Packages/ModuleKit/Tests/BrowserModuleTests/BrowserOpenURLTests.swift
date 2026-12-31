import Foundation
import Testing
import ModuleKit
@testable import ModuleHost
import BrowserContracts
@testable import BrowserModule

/// The Browser's side of OpenURL (ISA-76, ISA-57): it registers in `start()`, opens the address in a new tab, selected,
/// asks the shell to show it on that tab, answers with the tab's ID, refuses bad input and a full tab list before showing
/// anything, and is `unavailable` once stopped. Calls go through the shell's real capability router, the way another
/// module's would.
@MainActor struct BrowserOpenURLTests {
    private let a = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
    private let b = "01J9ZQ3M6V8X0B2C4D5E6F7G8B"
    private let one = URL(string: "http://127.0.0.1:8080/one")!
    private let two = URL(string: "http://127.0.0.1:8080/two")!
    private let page = URL(string: "https://example.com/read?later=1")!

    /// What the module asked the shell to show; the shell answers with session S1 (or nil when told to refuse), counting
    /// each open as the host does (`ModuleSession.opening`).
    @MainActor final class ShowRecorder {
        private(set) var shown: [String?] = []
        var refuses = false
        var shell: ShellInteraction {
            ShellInteraction(setBadge: { _ in }, returnHome: {}, open: { [weak self] destination in
                guard let self else { return nil }
                shown.append(destination)
                return refuses ? nil : ModuleSession(id: "S1", destination: destination, opening: shown.count)
            })
        }
    }

    /// A started Browser on a real router, and a bus in another module's name to call it with.
    private struct Started {
        let module: BrowserModule
        let engine: FakeBrowserEngine
        let repository: InMemoryBrowserTabRepository
        let caller: RunCapabilityBus
        let run: ModuleRun
    }

    private func started(_ services: TestServices, shows: ShowRecorder, saved: SavedTabs = .empty, tabLimit: Int = BrowserScreenModel.defaultTabLimit) async throws -> Started {
        let router = CapabilityRouter()
        let run = ModuleRun(moduleID: BrowserModule.descriptor.id)
        let engine = FakeBrowserEngine()
        let repository = InMemoryBrowserTabRepository(saved)
        let module = BrowserModule(
            context: services.context(shell: shows.shell, capabilities: RunCapabilityBus(router: router, run: run)),
            engine: engine, repository: repository, tabLimit: tabLimit
        )
        try await module.start()
        return Started(module: module, engine: engine, repository: repository, caller: RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("test.caller"))), run: run)
    }

    @Test(.timeLimit(.minutes(1))) func openURLOpensANewSelectedTabAndShowsTheBrowserOnIt() async throws {
        let services = try TestServices()
        let shows = ShowRecorder()
        let browser = try await started(services, shows: shows)

        let output = try await browser.caller.perform(OpenURL.self, input: OpenURL.Input(url: page))

        #expect(ULID.isCanonical(output.tabID))
        #expect(shows.shown == ["tab:\(output.tabID)"], "The shell shows the Browser on the new tab")
        let model = try #require(browser.module.screen.current)
        #expect(model.selectedTabID == output.tabID)
        #expect(!model.isAtHome)
        #expect(model.tabs.count == 2, "A first run's blank tab, then the new one")
        #expect(browser.engine.pages.last?.calls == [.load(page)])
        #expect(browser.module.accepts(destination: BrowserDestination.make(tabID: output.tabID)))
        await model.flush()
        #expect(browser.repository.stored.tabs.last == SavedTab(id: output.tabID, url: page, title: ""))
        #expect(browser.repository.stored.selectedID == output.tabID)
        await browser.module.stop()
    }

    /// With the Browser already open, the new tab goes after the last one, the tab left behind pauses (ISA-90's rule), and
    /// the tabs window closes. The screen's own follow of the destination then finds the tab already selected.
    @Test(.timeLimit(.minutes(1))) func anOpenBrowserGetsTheTabAfterItsLastAndPausesTheTabLeftBehind() async throws {
        let services = try TestServices()
        let shows = ShowRecorder()
        let saved = SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One"), SavedTab(id: b, url: two, title: "Two")], selectedID: a)
        let browser = try await started(services, shows: shows, saved: saved)
        let model = browser.module.screen.model(for: ModuleSession(id: "S1"))
        await model.load()
        model.preparePage()
        model.showTabs()
        let left = try #require(browser.engine.pages.first)

        let output = try await browser.caller.perform(OpenURL.self, input: OpenURL.Input(url: page))

        #expect(browser.module.screen.current === model, "The same session keeps its model")
        #expect(model.tabs.map(\.id) == [a, b, output.tabID])
        #expect(model.selectedTabID == output.tabID)
        #expect(!model.showingTabs)
        #expect(left.calls.contains(.pauseMedia))
        await model.follow(destination: "tab:\(output.tabID)", opening: 1)
        #expect(model.selectedTabID == output.tabID)
        await browser.module.stop()
    }

    /// The screen can follow the destination before the handler has added the tab (both run on the main actor, in either
    /// order); the tab is selected either way, and a lock's rebuild of that opening later doesn't drag the user back to it.
    @Test(.timeLimit(.minutes(1))) func aFollowThatRunsBeforeTheTabArrivesStillEndsOnIt() async throws {
        let services = try TestServices()
        let shows = ShowRecorder()
        let saved = SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One")], selectedID: a)
        let browser = try await started(services, shows: shows, saved: saved)
        let model = browser.module.screen.model(for: ModuleSession(id: "S1"))
        let destination = BrowserDestination.make(tabID: b)

        await model.follow(destination: destination, opening: 1)
        #expect(model.selectedTabID == a, "Not there yet")
        try model.openTab(id: b, loading: page, opening: 1)
        #expect(model.selectedTabID == b)
        model.selectTab(id: a)
        await model.follow(destination: destination, opening: 1)
        #expect(model.selectedTabID == a, "The user's later choice stands")
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func badInputIsRefusedAndNothingIsShown() async throws {
        let services = try TestServices()
        let shows = ShowRecorder()
        let browser = try await started(services, shows: shows)
        let caller = browser.caller

        await #expect(throws: OpenURL.Failure.unsupportedURL) { try await caller.perform(OpenURL.self, input: OpenURL.Input(url: URL(string: "javascript:alert(1)")!)) }
        await #expect(throws: OpenURL.Failure.urlTooLong) {
            try await caller.perform(OpenURL.self, input: OpenURL.Input(url: URL(string: "https://example.com/" + String(repeating: "a", count: OpenURL.Input.maxURLLength))!))
        }

        #expect(shows.shown.isEmpty)
        #expect(browser.module.screen.current == nil)
        await browser.module.stop()
    }

    /// At the tab limit the open screen refuses before showing anything, so the user isn't pulled away for nothing.
    @Test(.timeLimit(.minutes(1))) func aFullTabListIsRefusedBeforeShowingAnything() async throws {
        let services = try TestServices()
        let shows = ShowRecorder()
        let saved = SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One"), SavedTab(id: b, url: two, title: "Two")], selectedID: a)
        let browser = try await started(services, shows: shows, saved: saved, tabLimit: 2)
        let model = browser.module.screen.model(for: ModuleSession(id: "S1"))
        await model.load()

        await #expect(throws: OpenURL.Failure.tabLimitReached) { try await browser.caller.perform(OpenURL.self, input: OpenURL.Input(url: page)) }

        #expect(shows.shown.isEmpty)
        #expect(model.tabs.map(\.id) == [a, b])
        await browser.module.stop()
    }

    /// With no screen built yet the tabs aren't read until the shell shows it; a full list is still refused, unchanged.
    @Test(.timeLimit(.minutes(1))) func aFullTabListFoundAfterShowingIsStillRefusedAndUnchanged() async throws {
        let services = try TestServices()
        let shows = ShowRecorder()
        let saved = SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One"), SavedTab(id: b, url: two, title: "Two")], selectedID: a)
        let browser = try await started(services, shows: shows, saved: saved, tabLimit: 2)

        await #expect(throws: OpenURL.Failure.tabLimitReached) { try await browser.caller.perform(OpenURL.self, input: OpenURL.Input(url: page)) }

        #expect(browser.module.screen.current?.tabs.map(\.id) == [a, b])
        await browser.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func unreadableTabsCannotOpenTheAddress() async throws {
        let services = try TestServices()
        let shows = ShowRecorder()
        let browser = try await started(services, shows: shows)
        browser.repository.failLoads()

        await #expect(throws: OpenURL.Failure.couldNotOpen) { try await browser.caller.perform(OpenURL.self, input: OpenURL.Input(url: page)) }
        await browser.module.stop()
    }

    /// The shell said no (this run ended, or the session couldn't open): the caller hears what it hears when the Browser
    /// isn't running, and no tab is made.
    @Test(.timeLimit(.minutes(1))) func aShellThatCannotShowTheBrowserMakesItUnavailable() async throws {
        let services = try TestServices()
        let shows = ShowRecorder()
        shows.refuses = true
        let browser = try await started(services, shows: shows)

        await #expect(throws: CapabilityError.unavailable(OpenURL.id)) { try await browser.caller.perform(OpenURL.self, input: OpenURL.Input(url: page)) }
        #expect(browser.module.screen.current == nil)
        await browser.module.stop()
    }

    /// A handler runs on the caller's task, so it can arrive just after `stop()`: it is `unavailable`, makes no model, and
    /// writes nothing.
    @Test(.timeLimit(.minutes(1))) func aCallReachingAStoppedBrowserIsUnavailable() async throws {
        let services = try TestServices()
        let shows = ShowRecorder()
        shows.refuses = true // the shell ignores an ended run's open
        let browser = try await started(services, shows: shows)
        await browser.module.stop()

        await #expect(throws: CapabilityError.unavailable(OpenURL.id)) {
            try await BrowserModule.openURL(OpenURL.Input(url: page), screen: browser.module.screen, shell: shows.shell)
        }
        #expect(browser.module.screen.current == nil)
        #expect(browser.repository.saves.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aFailedStartDoesNotOfferOpenURL() async throws {
        let services = try TestServices()
        let router = CapabilityRouter()
        let repository = InMemoryBrowserTabRepository()
        repository.failOpen()
        let module = BrowserModule(
            context: services.context(capabilities: RunCapabilityBus(router: router, run: ModuleRun(moduleID: BrowserModule.descriptor.id))),
            engine: FakeBrowserEngine(), repository: repository
        )
        await #expect(throws: (any Error).self) { try await module.start() }

        let caller = RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("test.caller")))
        await #expect(throws: CapabilityError.unavailable(OpenURL.id)) { try await caller.perform(OpenURL.self, input: OpenURL.Input(url: page)) }
        await module.stop()
    }
}
