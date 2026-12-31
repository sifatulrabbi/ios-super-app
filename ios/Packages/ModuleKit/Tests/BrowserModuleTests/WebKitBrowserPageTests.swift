import Foundation
import Testing
@testable import BrowserModule

/// The real page's own logic, on a fake web view: how it closes, how it reacts to the web content process ending, and
/// what it reports. Whether `WKWebView` and its delegate call these at the right times is for the simulator tests.
@MainActor struct WebKitBrowserPageTests {
    private let one = URL(string: "http://127.0.0.1:8080/one")!

    private func page() -> (WebKitBrowserPage, FakeWebView, Recorder) {
        let webView = FakeWebView()
        let page = WebKitBrowserPage(webView: webView)
        let recorder = Recorder()
        page.onEvent = { recorder.events.append($0) }
        return (page, webView, recorder)
    }

    /// Stop, then pause its audio and video and close any picture in picture or full-screen player (ISA-90: media plays on
    /// in the background, so a sign-out, an erase, or a Recents close must end it now, not whenever WebKit lets the web
    /// view go), then `about:blank` so nothing on the page keeps running, then out of its container and released: a web
    /// view still held would keep the data store "in use" and the cleanup would have to wait for it.
    /// The page never touches the web view's delegates (`BrowserWebView` has no way to): the web view keeps its own, so
    /// it lives as long as the web view does (see `WebKitBrowserPage`; the simulator test checks the real one).
    @Test func closeStopsEndsItsMediaLoadsBlankThenTakesTheWebViewOutAndLetsItGo() {
        let webView = FakeWebView()
        let page = WebKitBrowserPage(webView: webView)

        page.close()

        #expect(webView.calls == [.stop, .pauseMedia, .closeMediaPresentations, .clear, .detach])
        #expect(page.webView == nil)
        #expect(page.hostView == nil)
    }

    @Test func theWebViewIsFreedOnceThePageClosed() {
        var webView: FakeWebView? = FakeWebView()
        weak let weakWebView = webView
        let page = WebKitBrowserPage(webView: webView!)
        webView = nil
        #expect(weakWebView != nil)
        page.close()
        #expect(weakWebView == nil)
    }

    @Test func closeIsSafeToRepeatAndLaterCallsDoNothing() {
        let (page, webView, recorder) = page()
        page.close()
        page.close()
        page.load(one)
        page.reload()
        page.goBack()
        page.contentProcessEnded()
        page.stateChanged()
        #expect(webView.calls == [.stop, .pauseMedia, .closeMediaPresentations, .clear, .detach])
        #expect(recorder.events.isEmpty)
    }

    @Test func theStateIsTheLastOneSeenAfterClose() {
        let (page, webView, _) = page()
        webView.pageState = BrowserPageState(url: one, title: "One")
        page.close()
        #expect(page.state == BrowserPageState(url: one, title: "One"))
    }

    @Test func callsReachTheWebView() {
        let (page, webView, _) = page()
        page.load(one)
        page.goBack()
        page.goForward()
        page.reload()
        page.stopLoading()
        page.pauseMedia()
        #expect(webView.calls == [.open(one), .back, .forward, .reloadPage, .stop, .pauseMedia])
    }

    /// ISA-75: a tab's history is WebKit's `interactionState`, taken from one web view and given to another; once the page
    /// closed there is none to take.
    @Test func theHistoryIsTheWebViewsInteractionStateAndGoesBackToANewOne() {
        let (page, webView, _) = page()
        webView.interactionState = "state of one"
        let history = page.history()
        #expect(history?.value as? String == "state of one")

        let (next, nextWebView, _) = self.page()
        next.restore(history!)
        #expect(nextWebView.interactionState as? String == "state of one")

        page.close()
        #expect(page.history() == nil)
        page.restore(history!) // closed: reaches no web view
    }

    @Test(.timeLimit(.minutes(1))) func aScriptReachesTheWebViewAndIsRefusedOnceClosed() async throws {
        let (page, webView, _) = page()
        webView.scriptAnswer = .success("answer")
        #expect(try await page.runScript("return x", arguments: ["x": 1]) == "answer")
        #expect(webView.scripts.first?.arguments["x"] as? Int == 1)
        #expect(page.isOnScreen)

        page.close()
        await #expect(throws: BrowserPageError.closed) { try await page.runScript("return x", arguments: [:]) }
        await #expect(throws: BrowserPageError.closed) { try await page.snapshot() }
        #expect(!page.isOnScreen)
        #expect(webView.scripts.count == 1)
    }

    /// iOS may end a page's web content process (memory pressure, a crash), leaving a blank view: the page reloads.
    @Test func theContentProcessEndingReloadsThePage() {
        let (page, webView, recorder) = page()
        page.contentProcessEnded()
        #expect(webView.calls == [.reloadPage])
        #expect(recorder.events.isEmpty)
    }

    /// A page that ends its process again before it finished loading isn't reloaded in a loop; the screen offers Retry.
    @Test func aSecondEndBeforeTheReloadFinishedIsReportedNotReloaded() {
        let (page, webView, recorder) = page()
        webView.pageState = BrowserPageState(url: one)
        page.contentProcessEnded()
        page.contentProcessEnded()
        #expect(webView.calls == [.reloadPage])
        #expect(recorder.events == [.failed(.pageCrashed, failingURL: one)])
    }

    @Test func aFinishedNavigationAllowsTheNextAutomaticReload() {
        let (page, webView, _) = page()
        page.contentProcessEnded()
        page.navigationFinished()
        page.contentProcessEnded()
        #expect(webView.calls == [.reloadPage, .reloadPage])
    }

    @Test func aStartedNavigationIsReportedThenTheState() {
        let (page, webView, recorder) = page()
        webView.pageState = BrowserPageState(url: one, isLoading: true)
        page.navigationStarted()
        #expect(recorder.events == [.started, .stateChanged(BrowserPageState(url: one, isLoading: true))])
    }

    @Test func aFailedNavigationReportsTheStateThenTheFailureWithItsAddress() {
        let (page, _, recorder) = page()
        page.navigationFailed(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: one]))
        #expect(recorder.events == [.stateChanged(BrowserPageState()), .failed(.cannotConnect, failingURL: one)])
    }

    @Test func aCancelledNavigationReportsOnlyTheState() {
        let (page, _, recorder) = page()
        page.navigationFailed(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        #expect(recorder.events == [.stateChanged(BrowserPageState())])
    }
}

@MainActor final class Recorder {
    var events: [BrowserPageEvent] = []
}
