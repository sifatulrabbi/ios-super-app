import Foundation
import Testing
import ModuleKit
@testable import BrowserModule

/// `tab:<ulid>` destinations (ISA-76): which ones the Browser accepts, and what its screen does when opened at one.
@MainActor struct BrowserRoutingTests {
    private let a = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
    private let b = "01J9ZQ3M6V8X0B2C4D5E6F7G8B"
    private let c = "01J9ZQ3M6V8X0B2C4D5E6F7G8C"
    private let one = URL(string: "http://127.0.0.1:8080/one")!
    private let two = URL(string: "http://127.0.0.1:8080/two")!
    private let three = URL(string: "http://127.0.0.1:8080/three")!

    /// Three saved tabs on pages one, two and three, the first selected.
    private var threeTabs: SavedTabs {
        SavedTabs(tabs: [SavedTab(id: a, url: one, title: "One"), SavedTab(id: b, url: two, title: "Two"), SavedTab(id: c, url: three, title: "Three")], selectedID: a)
    }

    private func module() throws -> BrowserModule {
        BrowserModule(context: try TestServices().context(), engine: FakeBrowserEngine(), repository: InMemoryBrowserTabRepository())
    }

    @Test func aDestinationIsTabThenTheID() {
        #expect(BrowserDestination.make(tabID: a) == "tab:\(a)")
        #expect(BrowserDestination.tabID(from: "tab:\(a)") == a)
    }

    /// The repo's ULID rule: case is normalized at the input boundary, so a lowercase ID is the same tab.
    @Test func aLowercaseIDIsAcceptedAndNormalizedToUppercase() throws {
        let lower = "tab:\(a.lowercased())"
        #expect(BrowserDestination.tabID(from: lower) == a)
        #expect(try module().accepts(destination: lower))
    }

    /// `accepts` runs on the main actor and can't wait for the tabs, so it checks the shape only.
    @Test(arguments: [
        "",
        "tab:",
        "tab:xyz",
        "TAB:01J9ZQ3M6V8X0B2C4D5E6F7G8A",
        "tab: 01J9ZQ3M6V8X0B2C4D5E6F7G8A",
        "tab:01J9ZQ3M6V8X0B2C4D5E6F7G8A ",
        "tab:01J9ZQ3M6V8X0B2C4D5E6F7G8",
        "tab:81J9ZQ3M6V8X0B2C4D5E6F7G8A",
        "note:01J9ZQ3M6V8X0B2C4D5E6F7G8A",
        "https://example.com",
        // Only ASCII is folded: a long s would uppercase to a valid `S`.
        "tab:01J9ZQ3M6V8X0B2C4D5E6F7G8\u{017F}",
    ])
    func aMalformedDestinationIsRefused(_ destination: String) throws {
        #expect(BrowserDestination.tabID(from: destination) == nil)
        #expect(try module().accepts(destination: destination) == false)
    }

    @Test(.timeLimit(.minutes(1))) func followingADestinationSelectsThatTabAndShowsItsPage() async throws {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine, repository: try await openRepository(threeTabs))
        model.showTabs()

        await model.follow(destination: "tab:\(c.lowercased())")

        #expect(model.selectedTabID == c)
        #expect(!model.showingTabs, "The tab shows, not the tabs window")
        #expect(engine.pages.last?.calls == [.load(three)])
    }

    /// A route can arrive before the tabs are read (a notification right after unlock); it waits for them.
    @Test(.timeLimit(.minutes(1))) func aDestinationWaitsForTheTabsToLoad() async throws {
        let repository = try await openRepository(threeTabs)
        let held = Gate()
        repository.holdNextLoad(until: held)
        let model = BrowserScreenModel(engine: FakeBrowserEngine(), writer: BrowserTabWriter(repository: repository), shell: ShellInteraction(setBadge: { _ in }, returnHome: {}))

        let following = Task { await model.follow(destination: "tab:\(b)") }
        #expect(await eventually { repository.loadsStarted == 1 })
        held.open()
        await following.value

        #expect(model.selectedTabID == b)
    }

    /// A tab closed since (or never there) leaves the Browser on the tab it shows.
    @Test(.timeLimit(.minutes(1))) func aTabThatIsGoneLeavesTheSelectionAlone() async throws {
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: try await openRepository(threeTabs))

        await model.follow(destination: "tab:01J9ZQ3M6V8X0B2C4D5E6F7G8D")

        #expect(model.selectedTabID == a)
    }

    /// The shell keeps the destination while the screen is open, so a lock's rebuild follows it again; by then the user
    /// may have moved on, and must not be dragged back.
    @Test(.timeLimit(.minutes(1))) func aDestinationIsFollowedOnceUntilAnOpeningWithoutOne() async throws {
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: try await openRepository(threeTabs))
        await model.follow(destination: "tab:\(b)")
        model.selectTab(id: c)

        await model.follow(destination: "tab:\(b)")
        #expect(model.selectedTabID == c, "A lock's rebuild leaves the user where they went")

        await model.follow(destination: nil)
        await model.follow(destination: "tab:\(b)")
        #expect(model.selectedTabID == b, "After an opening from Home, the same route works again")
    }
}
