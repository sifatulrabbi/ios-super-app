import Foundation
import Testing
@testable import BrowserModule

/// The screen's state with a fake page: the address bar, back and forward, failures and Retry, and closing.
@MainActor struct BrowserScreenModelTests {
    private let one = URL(string: "http://127.0.0.1:8080/one")!
    private let two = URL(string: "http://127.0.0.1:8080/two")!

    private func model() -> (BrowserScreenModel, FakeBrowserEngine) {
        let engine = FakeBrowserEngine()
        return (BrowserScreenModel(engine: engine), engine)
    }

    @Test func preparingThePageIsSafeToRepeat() throws {
        let (model, engine) = model()
        model.preparePage()
        model.preparePage()
        #expect(engine.pages.count == 1)
        #expect(model.page === engine.pages.first)
    }

    @Test func submittingAnAddressLoadsIt() throws {
        let (model, engine) = model()
        model.beginEditingAddress()
        model.addressDraft = "  http://127.0.0.1:8080/one "
        model.submitAddress()
        let page = try #require(engine.pages.first)
        #expect(page.calls == [.load(one)])
        #expect(model.addressDraft == one.absoluteString)
        #expect(!model.isEditingAddress)
    }

    @Test func aBareHostOpensOverHTTPSAndWordsAreSearched() throws {
        let (model, engine) = model()
        model.addressDraft = "example.com"
        model.submitAddress()
        model.addressDraft = "swift testing"
        model.submitAddress()
        #expect(try #require(engine.pages.first).calls == [.load(URL(string: "https://example.com")!), .load(URL(string: "https://duckduckgo.com/?q=swift%20testing")!)])
    }

    @Test func aRefusedAddressSaysSoAndLoadsNothing() throws {
        let (model, engine) = model()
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

    @Test func blankInputDoesNothing() {
        let (model, engine) = model()
        model.addressDraft = "   "
        model.submitAddress()
        #expect(engine.pages.isEmpty)
        #expect(!model.refusedAddress)
    }

    @Test func thePagesStateReachesTheScreenAndTheBar() throws {
        let (model, engine) = model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        page.send(.stateChanged(BrowserPageState(url: two, title: "Two", canGoBack: true)))
        #expect(model.state.canGoBack)
        #expect(!model.state.canGoForward)
        #expect(model.addressDraft == two.absoluteString)
    }

    @Test func backAndForwardGoToThePage() throws {
        let (model, engine) = model()
        model.preparePage()
        model.goBack()
        model.goForward()
        model.reload()
        model.stopLoading()
        #expect(try #require(engine.pages.first).calls == [.goBack, .goForward, .reload, .stopLoading])
    }

    /// While the user edits the address, the page's changes (a title arriving, a redirect) don't overwrite it.
    @Test func editingTheBarLeavesWhatWasTypedAlone() throws {
        let (model, engine) = model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        model.beginEditingAddress()
        model.addressDraft = "exam"
        page.send(.stateChanged(BrowserPageState(url: one, title: "One")))
        #expect(model.addressDraft == "exam")
    }

    @Test func cancelPutsThePagesAddressBack() throws {
        let (model, engine) = model()
        model.preparePage()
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
    @Test func losingFocusWithoutGoPutsThePagesAddressBack() throws {
        let (model, engine) = model()
        model.preparePage()
        try #require(engine.pages.first).send(.stateChanged(BrowserPageState(url: one)))
        model.addressFocusChanged(true)
        #expect(model.isEditingAddress)
        model.addressDraft = "not finished"
        model.addressFocusChanged(false)
        #expect(model.addressDraft == one.absoluteString)
        #expect(!model.isEditingAddress)
    }

    /// Go ends editing before the view drops focus, so the focus change leaves the new address and its load alone.
    @Test func losingFocusAfterGoKeepsTheNewAddress() throws {
        let (model, engine) = model()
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

    /// A refused address keeps focus so it can be fixed; if focus then leaves, the refusal goes with the edit.
    @Test func losingFocusAfterARefusedAddressClearsTheRefusal() throws {
        let (model, engine) = model()
        model.preparePage()
        try #require(engine.pages.first).send(.stateChanged(BrowserPageState(url: one)))
        model.addressFocusChanged(true)
        model.addressDraft = "javascript:x"
        model.submitAddress()
        #expect(model.refusedAddress)
        model.addressFocusChanged(false)
        #expect(!model.refusedAddress)
        #expect(model.addressDraft == one.absoluteString)
    }

    @Test func aBlankPageShowsAnEmptyBar() throws {
        let (model, engine) = model()
        model.preparePage()
        try #require(engine.pages.first).send(.stateChanged(BrowserPageState(url: URL(string: "about:blank"))))
        #expect(model.addressDraft == "")
    }

    /// A failure shows with the address that failed; Retry loads that address (WebKit's own goes back to the last page).
    @Test func aFailureShowsAndRetryLoadsTheAddressThatFailed() throws {
        let (model, engine) = model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        page.send(.stateChanged(BrowserPageState(url: one)))
        page.send(.failed(.cannotConnect, failingURL: two))
        #expect(model.failure == .cannotConnect)
        #expect(model.addressDraft == two.absoluteString)

        model.retry()
        #expect(model.failure == nil)
        #expect(page.calls == [.load(two)])
    }

    @Test func retryWithoutAnAddressReloads() throws {
        let (model, engine) = model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        page.send(.failed(.pageCrashed, failingURL: nil))
        model.retry()
        #expect(page.calls == [.reload])
    }

    @Test func retryWithNoFailureDoesNothing() throws {
        let (model, engine) = model()
        model.preparePage()
        model.retry()
        #expect(try #require(engine.pages.first).calls.isEmpty)
    }

    @Test func theNextNavigationClearsTheFailure() throws {
        let (model, engine) = model()
        model.preparePage()
        let page = try #require(engine.pages.first)
        page.send(.failed(.offline, failingURL: one))
        page.send(.started)
        #expect(model.failure == nil)
    }

    @Test func submittingAnAddressClearsTheFailure() throws {
        let (model, engine) = model()
        model.preparePage()
        try #require(engine.pages.first).send(.failed(.offline, failingURL: one))
        model.addressDraft = two.absoluteString
        model.submitAddress()
        #expect(model.failure == nil)
    }

    /// Leaving the screen (Home, Recents, a lock) pauses the page's audio and video; before there's a page, nothing happens.
    @Test func leavingTheScreenPausesItsMedia() throws {
        let (model, engine) = model()
        model.screenDisappeared()
        #expect(engine.pages.isEmpty, "Leaving makes no page")
        model.preparePage()
        model.screenDisappeared()
        #expect(try #require(engine.pages.first).calls == [.pauseMedia])
    }

    @Test func leavingAfterCloseTouchesNothing() throws {
        let (model, engine) = model()
        model.preparePage()
        model.close()
        model.screenDisappeared()
        #expect(try #require(engine.pages.first).calls == [.close])
    }

    @Test func anEngineThatCantMakeAPageIsShownAsUnavailable() {
        let (model, engine) = model()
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
    @Test func noEngineIsShownAsUnavailable() {
        let model = BrowserScreenModel(engine: nil)
        model.preparePage()
        #expect(model.pageUnavailable)
        #expect(model.page == nil)
        model.addressDraft = "example.com"
        model.submitAddress()
        #expect(model.page == nil)
    }

    @Test func closeClosesThePageAndLaterCallsDoNothing() throws {
        let (model, engine) = model()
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
