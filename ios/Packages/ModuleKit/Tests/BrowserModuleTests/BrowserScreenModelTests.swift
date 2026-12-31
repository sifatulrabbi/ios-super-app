import Foundation
import Testing
@testable import BrowserModule

/// The screen's state with a fake page, on the selected (here the only) tab: the address field, back and forward, failures
/// and Retry, and closing. Tabs themselves are in `BrowserTabsTests`; home and the tabs window in `BrowserHomeTests`.
@MainActor struct BrowserScreenModelTests {
    private let one = URL(string: "http://127.0.0.1:8080/one")!
    private let two = URL(string: "http://127.0.0.1:8080/two")!

    /// A model that has loaded an empty tabs file, so it has one blank tab and no page yet.
    private func model() async -> (BrowserScreenModel, FakeBrowserEngine) {
        let engine = FakeBrowserEngine()
        let model = await loadedModel(engine: engine)
        return (model, engine)
    }

    @Test(.timeLimit(.minutes(1))) func preparingThePageIsSafeToRepeat() async throws {
        let (model, engine) = await model()
        model.preparePage()
        model.preparePage()
        #expect(engine.pages.count == 1)
        #expect(model.page === engine.pages.first)
    }

    @Test(.timeLimit(.minutes(1))) func submittingAnAddressLoadsIt() async throws {
        let (model, engine) = await model()
        model.beginEditingAddress()
        model.addressDraft = "  http://127.0.0.1:8080/one "
        model.submitAddress()
        let page = try #require(engine.pages.first)
        #expect(page.calls == [.load(one)])
        #expect(model.addressDraft == one.absoluteString)
        #expect(!model.isEditingAddress)
    }

    @Test(.timeLimit(.minutes(1))) func aBareHostOpensOverHTTPSAndWordsAreSearched() async throws {
        let (model, engine) = await model()
        model.addressDraft = "example.com"
        model.submitAddress()
        model.addressDraft = "swift testing"
        model.submitAddress()
        #expect(try #require(engine.pages.first).calls == [.load(URL(string: "https://example.com")!), .load(URL(string: "https://duckduckgo.com/?q=swift%20testing")!)])
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedAddressSaysSoAndLoadsNothing() async throws {
        let (model, engine) = await model()
        model.preparePage()
        model.beginEditingAddress()
        model.addressDraft = "javascript:alert(1)"
        model.submitAddress()
        #expect(model.refusedAddress)
        #expect(model.isEditingAddress, "The bar stays open to fix the address")
        #expect(try #require(engine.pages.first).calls.isEmpty)

        model.addressDraft = "example.com"
        model.submitAddress()
        #expect(!model.refusedAddress)
    }

    @Test(.timeLimit(.minutes(1))) func blankInputDoesNothing() async {
        let (model, engine) = await model()
        model.addressDraft = "   "
        model.submitAddress()
        #expect(engine.pages.isEmpty)
        #expect(!model.refusedAddress)
    }

    @Test(.timeLimit(.minutes(1))) func thePagesStateReachesTheScreenAndTheField() async throws {
        let (model, engine) = await model()
        search(model, for: one)
        let page = try #require(engine.pages.first)
        page.send(.stateChanged(BrowserPageState(url: two, title: "Two", canGoBack: true)))
        #expect(model.state.canGoBack)
        #expect(!model.state.canGoForward)
        #expect(model.addressDraft == two.absoluteString)
    }

    @Test(.timeLimit(.minutes(1))) func backAndForwardGoToThePageWhenItHasHistory() async throws {
        let (model, engine) = await model()
        search(model, for: one)
        let page = try #require(engine.pages.first)
        page.send(.stateChanged(BrowserPageState(url: two, canGoBack: true, canGoForward: true)))
        model.goBack()
        model.goForward()
        model.reload()
        model.stopLoading()
        #expect(page.calls == [.load(one), .goBack, .goForward, .reload, .stopLoading])
        #expect(!model.isAtHome)
    }

    /// While the user edits the address, the page's changes (a title arriving, a redirect) don't overwrite it.
    @Test(.timeLimit(.minutes(1))) func editingTheFieldLeavesWhatWasTypedAlone() async throws {
        let (model, engine) = await model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        model.beginEditingAddress()
        model.addressDraft = "exam"
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        #expect(model.addressDraft == "exam")
    }

    @Test(.timeLimit(.minutes(1))) func cancelPutsThePagesAddressBack() async throws {
        let (model, engine) = await model()
        search(model, for: one)
        try #require(engine.pages.first).send(.stateChanged(BrowserPageState(url: one)))
        model.beginEditingAddress()
        model.addressDraft = "javascript:x"
        model.submitAddress()
        model.cancelEditingAddress()
        #expect(model.addressDraft == one.absoluteString)
        #expect(!model.isEditingAddress)
        #expect(!model.refusedAddress)
    }

    /// Focus leaving the bar without Go (a tap on the page, say) works like Cancel: the page's address comes back.
    @Test(.timeLimit(.minutes(1))) func losingFocusWithoutGoPutsThePagesAddressBack() async throws {
        let (model, engine) = await model()
        search(model, for: one)
        try #require(engine.pages.first).send(.stateChanged(BrowserPageState(url: one)))
        model.addressFocusChanged(true)
        #expect(model.isEditingAddress)
        model.addressDraft = "not finished"
        model.addressFocusChanged(false)
        #expect(model.addressDraft == one.absoluteString)
        #expect(!model.isEditingAddress)
    }

    /// Go ends editing before the view drops focus, so the focus change leaves the new address and its load alone.
    @Test(.timeLimit(.minutes(1))) func losingFocusAfterGoKeepsTheNewAddress() async throws {
        let (model, engine) = await model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        page.send(.stateChanged(BrowserPageState(url: one)))
        model.addressFocusChanged(true)
        model.addressDraft = two.absoluteString
        model.submitAddress()
        model.addressFocusChanged(false)
        #expect(model.addressDraft == two.absoluteString)
        #expect(page.calls == [.load(two)])
    }

    /// SwiftUI's Return can take the focus away, so a refused address outlives focus leaving: it stays, with its reason,
    /// to be fixed. Cancel (or closing the "i" sheet) puts the page's address back.
    @Test(.timeLimit(.minutes(1))) func aRefusedAddressOutlivesFocusLeavingUntilCancel() async throws {
        let (model, engine) = await model()
        search(model, for: one)
        try #require(engine.pages.first).send(.stateChanged(BrowserPageState(url: one)))
        model.addressFocusChanged(true)
        model.addressDraft = "javascript:x"
        model.submitAddress()
        #expect(model.refusedAddress)
        model.addressFocusChanged(false)
        #expect(model.refusedAddress)
        #expect(model.addressDraft == "javascript:x")
        model.cancelEditingAddress()
        #expect(!model.refusedAddress)
        #expect(model.addressDraft == one.absoluteString)
    }

    @Test(.timeLimit(.minutes(1))) func aBlankPageShowsAnEmptyBar() async throws {
        let (model, engine) = await model()
        model.preparePage()
        try #require(engine.pages.first).send(.stateChanged(BrowserPageState(url: URL(string: "about:blank"))))
        #expect(model.addressDraft == "")
    }

    /// A failure shows with the address that failed; Retry loads that address (WebKit's own goes back to the last page).
    @Test(.timeLimit(.minutes(1))) func aFailureShowsAndRetryLoadsTheAddressThatFailed() async throws {
        let (model, engine) = await model()
        search(model, for: one)
        let page = try #require(engine.pages.first)
        page.send(.stateChanged(BrowserPageState(url: one)))
        page.send(.failed(.cannotConnect, failingURL: two))
        #expect(model.failure == .cannotConnect)
        #expect(model.addressDraft == two.absoluteString)
        #expect(model.pageAddress == two.absoluteString, "The \"i\" sheet shows and copies the address that failed")

        model.retry()
        #expect(model.failure == nil)
        #expect(page.calls == [.load(one), .load(two)])
    }

    @Test(.timeLimit(.minutes(1))) func retryWithoutAnAddressReloads() async throws {
        let (model, engine) = await model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        page.send(.failed(.pageCrashed, failingURL: nil))
        model.retry()
        #expect(page.calls == [.reload])
    }

    @Test(.timeLimit(.minutes(1))) func retryWithNoFailureDoesNothing() async throws {
        let (model, engine) = await model()
        model.preparePage()
        model.retry()
        #expect(try #require(engine.pages.first).calls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func theNextNavigationClearsTheFailure() async throws {
        let (model, engine) = await model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        page.send(.failed(.offline, failingURL: one))
        page.send(.started)
        #expect(model.failure == nil)
    }

    @Test(.timeLimit(.minutes(1))) func submittingAnAddressClearsTheFailure() async throws {
        let (model, engine) = await model()
        model.preparePage()
        try #require(engine.pages.first).send(.failed(.offline, failingURL: one))
        model.addressDraft = two.absoluteString
        model.submitAddress()
        #expect(model.failure == nil)
    }

    /// ISA-90: leaving the screen (the shell's Home, Recents, a lock) doesn't pause the page, so its audio, and a video in
    /// picture in picture, carry on in the background and over the PIN gate (WebKit itself pauses a video playing in the
    /// page while the app is away). Before there's a page, nothing happens.
    @Test(.timeLimit(.minutes(1))) func leavingTheScreenKeepsItsMediaPlaying() async throws {
        let (model, engine) = await model()
        model.screenDisappeared()
        #expect(engine.pages.isEmpty, "Leaving makes no page")
        model.preparePage()
        model.screenDisappeared()
        #expect(try #require(engine.pages.first).calls == [], "No pause, no stop")
    }

    @Test(.timeLimit(.minutes(1))) func leavingAfterCloseTouchesNothing() async throws {
        let (model, engine) = await model()
        model.preparePage()
        model.close()
        model.screenDisappeared()
        #expect(try #require(engine.pages.first).calls == [.close])
    }

    @Test(.timeLimit(.minutes(1))) func anEngineThatCantMakeAPageIsShownAsUnavailable() async {
        let (model, engine) = await model()
        engine.failMakingPages = true
        model.preparePage()
        #expect(model.pageUnavailable)
        #expect(model.page == nil)
        model.addressDraft = "example.com"
        model.submitAddress()
        #expect(engine.pages.isEmpty)
    }

    /// A workspace ID that names no store gives the module no engine. Its start fails first, so the screen isn't built;
    /// should it be, it says the browser isn't available rather than crash.
    @Test(.timeLimit(.minutes(1))) func noEngineIsShownAsUnavailable() async {
        let model = await loadedModel(engine: nil)
        model.preparePage()
        #expect(model.pageUnavailable)
        #expect(model.page == nil)
        model.addressDraft = "example.com"
        model.submitAddress()
        #expect(model.page == nil)
    }

    @Test(.timeLimit(.minutes(1))) func closeClosesThePageAndLaterCallsDoNothing() async throws {
        let (model, engine) = await model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        model.close()
        model.close()
        model.addressDraft = "example.com"
        model.submitAddress()
        model.preparePage()
        page.send(.stateChanged(BrowserPageState(url: one)))
        #expect(page.calls == [.close])
        #expect(model.page == nil)
        #expect(engine.pages.count == 1)
        #expect(model.state == BrowserPageState())
    }
}
