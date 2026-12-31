import Foundation
import Testing
import ModuleKit
@testable import ModuleHost
import BrowserContracts
@testable import BrowserModule

/// Two OpenURL calls that overlap while a cold Browser reads its tabs: the shell shows the second caller's tab last, so
/// that is the tab selected, and a route back to a tab OpenURL made shows it again after the user left it.
@MainActor struct BrowserOpenURLOverlapTests {
    private let one = URL(string: "https://example.com/one")!
    private let two = URL(string: "https://example.com/two")!

    /// Stands in for the shell and the screen: each open queues behind the last (as the host's session chain does), counts
    /// as a new opening, and, like `BrowserView`'s `.task(id:)`, cancels the previous follow and starts one for it.
    @MainActor final class Shell {
        private(set) var shown: [String?] = []
        var screen: SessionScreenModel<BrowserScreenModel>?
        private(set) var follows: [Task<Void, Never>] = []
        /// The first open waits for it, as the host's open waits for the session store.
        var holdFirstOpen: Gate?
        private var queue: Task<Void, Never>?
        private(set) var opensStarted = 0

        var interaction: ShellInteraction {
            ShellInteraction(setBadge: { _ in }, returnHome: {}, open: { [weak self] destination in
                guard let self else { return nil }
                opensStarted += 1
                let previous = queue
                let hold = opensStarted == 1 ? holdFirstOpen : nil
                let mine = Task { await previous?.value; await hold?.wait() }
                queue = mine
                await mine.value
                shown.append(destination)
                let session = ModuleSession(id: "S1", destination: destination, opening: shown.count)
                if let screen {
                    follows.last?.cancel()
                    let model = screen.model(for: session)
                    follows.append(Task { await model.follow(destination: destination, opening: session.opening) })
                }
                return session
            })
        }

        func settle() async { for follow in follows { await follow.value } }
    }

    @Test(.timeLimit(.minutes(1))) func theLastOverlappingCallersTabIsSelected() async throws {
        let services = try TestServices()
        let shell = Shell()
        let router = CapabilityRouter()
        let repository = InMemoryBrowserTabRepository()
        let module = BrowserModule(
            context: services.context(shell: shell.interaction, capabilities: RunCapabilityBus(router: router, run: ModuleRun(moduleID: BrowserModule.descriptor.id))),
            engine: FakeBrowserEngine(), repository: repository
        )
        shell.screen = module.screen
        try await module.start()
        let caller = RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("test.caller")))
        let loadHeld = Gate()
        repository.holdNextLoad(until: loadHeld)
        let openHeld = Gate()
        shell.holdFirstOpen = openHeld

        let first = Task { try await caller.perform(OpenURL.self, input: OpenURL.Input(url: one)) }
        #expect(await eventually { shell.opensStarted == 1 })
        let second = Task { try await caller.perform(OpenURL.self, input: OpenURL.Input(url: two)) }
        #expect(await eventually { shell.opensStarted == 2 })
        openHeld.open()
        #expect(await eventually { shell.shown.count == 2 && repository.loadsStarted == 1 })
        for _ in 0..<50 { await Task.yield() }
        loadHeld.open()
        let firstTab = try await first.value.tabID
        let secondTab = try await second.value.tabID
        await shell.settle()

        let model = try #require(module.screen.current)
        #expect(shell.shown.last == "tab:\(secondTab)")
        #expect(model.selectedTabID == secondTab)
        #expect(model.tabs.map(\.id).suffix(2) == [firstTab, secondTab] || model.tabs.map(\.id).suffix(2) == [secondTab, firstTab], "Both tabs were made")
        await module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aRouteBackToATabOpenURLMadeShowsItAfterTheUserLeftIt() async throws {
        let services = try TestServices()
        let shell = Shell()
        let router = CapabilityRouter()
        let module = BrowserModule(
            context: services.context(shell: shell.interaction, capabilities: RunCapabilityBus(router: router, run: ModuleRun(moduleID: BrowserModule.descriptor.id))),
            engine: FakeBrowserEngine(), repository: InMemoryBrowserTabRepository()
        )
        shell.screen = module.screen
        try await module.start()
        let caller = RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("test.caller")))

        let opened = try await caller.perform(OpenURL.self, input: OpenURL.Input(url: one)).tabID
        await shell.settle()
        let model = try #require(module.screen.current)
        let other = try #require(model.tabs.first { $0.id != opened }?.id)
        model.selectTab(id: other)

        // A lock's rebuild of that opening leaves the user where they went; a new route (the agent's) shows the tab again.
        await model.follow(destination: "tab:\(opened)", opening: 1)
        #expect(model.selectedTabID == other)
        await model.follow(destination: "tab:\(opened)", opening: 2)
        #expect(model.selectedTabID == opened)
        await module.stop()
    }
}
