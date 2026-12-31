import Foundation
import Testing
@testable import BrowserModule

/// A tab that arrives from outside (OpenURL, or a followed `tab:` destination) isn't left under the "i" sheet.
@MainActor struct BrowserInfoSheetRouteTests {
    private let a = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
    private let b = "01J9ZQ3M6V8X0B2C4D5E6F7G8B"
    private let page = URL(string: "https://example.com/read")!

    @Test(.timeLimit(.minutes(1))) func openingATabFromOutsideClosesTheInfoSheet() async throws {
        let model = await loadedModel(engine: FakeBrowserEngine())
        search(model, for: page)
        model.showInfo()
        try model.openTab(id: b, loading: page, opening: 1)
        #expect(!model.showingInfo)
    }

    @Test(.timeLimit(.minutes(1))) func followingATabDestinationClosesTheInfoSheet() async throws {
        let repository = try await openRepository(SavedTabs(tabs: [SavedTab(id: a, url: page, title: "A"), SavedTab(id: b, url: page, title: "B")], selectedID: a))
        let model = await loadedModel(engine: FakeBrowserEngine(), repository: repository)
        model.preparePage()
        model.showInfo()
        await model.follow(destination: "tab:\(b)", opening: 1)
        #expect(model.selectedTabID == b)
        #expect(!model.showingInfo)
    }
}
