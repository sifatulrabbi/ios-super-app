import Foundation
import WebKit

/// The few things `WebKitBrowserPage` asks of its web view, so the page's own logic (close order, reload after a crash,
/// failures) is tested with a fake. `WKWebView` is the real one.
@MainActor protocol BrowserWebView: AnyObject {
    var pageState: BrowserPageState { get }
    var view: PlatformView { get }
    func open(_ url: URL)
    func back()
    func forward()
    func reloadPage()
    func stop()
    func pauseMedia()
    /// Closes a picture-in-picture window or full-screen player showing the page's video.
    func closeMediaPresentations()
    /// Loads `about:blank`, so nothing on the old page keeps running.
    func clear()
    /// WebKit's opaque back and forward history (`WKWebView.interactionState`). Setting it loads its current entry.
    var interactionState: Any? { get set }
    /// Takes the view out of whatever shows it.
    func detach()
    var hasHistory: Bool { get }
    var isOnScreen: Bool { get }
    /// Answers later, once, rather than being `async`: an `async` call would keep the web view (and so the account's data
    /// store) alive until a hung page answered, long after the page closed.
    func runScript(_ body: String, arguments: [String: Any], completion: @escaping @MainActor (Result<String, any Error>) -> Void)
    func snapshot(completion: @escaping @MainActor (Result<CGImage, any Error>) -> Void)
}

/// One tab on a `WKWebView`. It owns the web view; the screen model owns the page.
///
/// The delegate is never taken from a live web view: the web view itself keeps it (`WebKitPageDelegate.attach`), so it
/// lives exactly as long as the web view, however long WebKit keeps that after `close()`. Two reasons, both seen:
/// without a `WKUIDelegate`, WebKit's answer to a page asking for the camera or microphone is to prompt, and capturing
/// with no usage description in the app's Info.plist ends the app; and a web view whose navigation delegate went away
/// while its last load (`close()`'s `about:blank`) was still deciding never finished that load, so WebKit never freed it
/// and its data store stayed "in use" for good (5 of 16 closes in a simulator probe, none once the web view kept it).
@MainActor final class WebKitBrowserPage: BrowserPage {
    private(set) var webView: (any BrowserWebView)?
    private var observations: [NSKeyValueObservation] = []
    private var lastState = BrowserPageState()
    /// Set by an automatic reload after the web content process ended; cleared when a navigation finishes. A second end
    /// while it is set is reported instead of reloaded, so a page that keeps crashing doesn't loop.
    private var reloadedAfterCrash = false

    var onEvent: ((BrowserPageEvent) -> Void)?

    init(webView: any BrowserWebView) {
        self.webView = webView
    }

    /// A page on a new `WKWebView` with `configuration`, which carries the account's data store.
    static func make(configuration: WKWebViewConfiguration) -> WebKitBrowserPage {
        // First, so it is there from each document's start, before any script of the page.
        configuration.userContentController.addUserScript(WKUserScript(source: BrowserPageScript.watch, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let delegate = WebKitPageDelegate.attach(to: webView)
        #if os(iOS)
        webView.scrollView.keyboardDismissMode = .interactive
        #endif
        let page = WebKitBrowserPage(webView: webView)
        delegate.page = page
        page.observe(webView)
        return page
    }

    private func observe(_ webView: WKWebView) {
        // KVO on a WKWebView fires on the main thread.
        let changed: @Sendable (WKWebView) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.stateChanged() } }
        observations = [
            webView.observe(\.url) { view, _ in changed(view) },
            webView.observe(\.title) { view, _ in changed(view) },
            webView.observe(\.canGoBack) { view, _ in changed(view) },
            webView.observe(\.canGoForward) { view, _ in changed(view) },
            webView.observe(\.isLoading) { view, _ in changed(view) },
            webView.observe(\.estimatedProgress) { view, _ in changed(view) },
        ]
    }

    var state: BrowserPageState { webView?.pageState ?? lastState }
    var hostView: PlatformView? { webView?.view }

    func load(_ url: URL) { webView?.open(url) }
    func goBack() { webView?.back() }
    func goForward() { webView?.forward() }
    func reload() { webView?.reloadPage() }
    func stopLoading() { webView?.stop() }
    func pauseMedia() { webView?.pauseMedia() }

    var hasHistory: Bool { webView?.hasHistory ?? false }
    var isOnScreen: Bool { webView?.isOnScreen ?? false }

    func runScript(_ body: String, arguments: [String: Any]) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            guard let webView else { return continuation.resume(throwing: BrowserPageError.closed) }
            webView.runScript(body, arguments: arguments) { continuation.resume(with: $0) }
        }
    }

    func snapshot() async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            guard let webView else { return continuation.resume(throwing: BrowserPageError.closed) }
            webView.snapshot { continuation.resume(with: $0) }
        }
    }

    /// Taken before `close()`, which loads `about:blank` and so changes the history.
    func history() -> BrowserHistory? { webView?.interactionState.map(BrowserHistory.init) }
    func restore(_ history: BrowserHistory) { webView?.interactionState = history.value }

    /// Stops loading, pauses the page's audio and video and closes its picture-in-picture window (media plays on in the
    /// background since ISA-90, so a sign-out or erase must end it at once, not when WebKit frees the web view), loads
    /// `about:blank` so no script or media on the page keeps running, then lets the web view (and with it its delegate and
    /// its hold on the data store) go. Releasing it, not only taking it off screen, is what lets the store be removed soon
    /// after `stop()`.
    func close() {
        guard let webView else { return }
        lastState = webView.pageState
        for observation in observations { observation.invalidate() }
        observations = []
        webView.stop()
        webView.pauseMedia()
        webView.closeMediaPresentations()
        webView.clear()
        webView.detach()
        self.webView = nil
        onEvent = nil
    }

    // MARK: From the delegate

    func navigationStarted() {
        onEvent?(.started)
        stateChanged()
    }

    func navigationFinished() {
        reloadedAfterCrash = false
        stateChanged()
    }

    func navigationFailed(_ error: any Error) {
        stateChanged()
        guard let failure = BrowserPolicy.loadFailure(from: error) else { return }
        onEvent?(.failed(failure, failingURL: BrowserPolicy.failingURL(of: error)))
    }

    /// iOS ended the page's web content process (memory, or a crash) and left a blank view: load the page again, once.
    func contentProcessEnded() {
        guard let webView else { return }
        if reloadedAfterCrash {
            onEvent?(.failed(.pageCrashed, failingURL: webView.pageState.url))
            return
        }
        reloadedAfterCrash = true
        webView.reloadPage()
    }

    func stateChanged() {
        guard webView != nil else { return }
        onEvent?(.stateChanged(state))
    }
}

/// The page's `WKNavigationDelegate` and `WKUIDelegate`. It decides through `BrowserPolicy` and reports to the page.
@MainActor final class WebKitPageDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var page: WebKitBrowserPage?

    nonisolated(unsafe) private static var ownerKey: UInt8 = 0

    /// A new delegate, set as both of `webView`'s delegates and kept by `webView` itself (WebKit holds delegates weakly),
    /// so it can never go before the web view does.
    static func attach(to webView: WKWebView) -> WebKitPageDelegate {
        let delegate = WebKitPageDelegate()
        objc_setAssociatedObject(webView, &ownerKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        return delegate
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { page?.navigationStarted() }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { page?.stateChanged() }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { page?.navigationFinished() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { page?.navigationFailed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { page?.navigationFailed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { page?.contentProcessEnded() }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        BrowserPolicy.allowsNavigation(to: navigationAction.request.url) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        (BrowserPolicy.authChallenge, nil)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if BrowserPolicy.loadsNewWindowInPlace(navigationAction.request.url) { webView.load(navigationAction.request) }
        return nil
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        BrowserPolicy.mediaCapture
    }

    #if os(iOS)
    func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(BrowserPolicy.motionAndOrientation)
    }
    #endif
}

extension WKWebView: BrowserWebView {
    var pageState: BrowserPageState {
        BrowserPageState(url: url, title: title ?? "", canGoBack: canGoBack, canGoForward: canGoForward, isLoading: isLoading, progress: estimatedProgress)
    }

    var view: PlatformView { self }
    func open(_ url: URL) { load(URLRequest(url: url)) }
    func back() { goBack() }
    func forward() { goForward() }
    func reloadPage() { reload() }
    func stop() { stopLoading() }
    func pauseMedia() { pauseAllMediaPlayback(completionHandler: nil) }
    func closeMediaPresentations() { closeAllMediaPresentations(completionHandler: nil) }
    func clear() { load(URLRequest(url: URL(string: "about:blank")!)) }
    func detach() { removeFromSuperview() }
    var hasHistory: Bool { backForwardList.currentItem != nil }
    /// Only while the app is active: in the background the view keeps its window (a PIN lock comes only on the way back),
    /// and in the app switcher `AppSwitcherCover` hides it.
    var isOnScreen: Bool {
        guard let window, !bounds.isEmpty else { return false }
        #if os(iOS)
        return window.windowScene?.activationState == .foregroundActive
        #else
        return true
        #endif
    }

    /// In WebKit's `defaultClient` world, so the page's own scripts can't see or change what runs.
    func runScript(_ body: String, arguments: [String: Any], completion: @escaping @MainActor (Result<String, any Error>) -> Void) {
        callAsyncJavaScript(body, arguments: arguments, in: nil, in: .defaultClient) { result in
            completion(result.flatMap { value in
                (value as? String).map(Result.success) ?? .failure(BrowserPageError.noAnswer)
            })
        }
    }

    func snapshot(completion: @escaping @MainActor (Result<CGImage, any Error>) -> Void) {
        takeSnapshot(with: nil) { image, error in
            #if os(iOS)
            let picture = image?.cgImage
            #else
            let picture = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            #endif
            completion(picture.map(Result.success) ?? .failure(error ?? BrowserPageError.noAnswer))
        }
    }
}
