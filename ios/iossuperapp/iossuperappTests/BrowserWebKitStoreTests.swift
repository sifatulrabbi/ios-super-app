import Foundation
import Testing
import WebKit
import ModuleKit
@testable import BrowserModule

/// The Browser's per-account stores on real WebKit, in the simulator (ISA-74). CI can't run these; they gate the PR
/// locally. Each test uses fresh workspace IDs, so stores left by an earlier run never meet these.
@MainActor @Suite(.serialized) struct BrowserWebKitStoreTests {
    /// Through the Browser's own directory, which starts WebKit first: WebKit's static list call crashes a process that
    /// hasn't started WebKit yet, as when this suite runs first (`BrowserStoreColdStartTests`).
    private func identifiers() async -> Set<UUID> { await WebKitBrowserStores().identifiers() }

    private func cookies(in store: WKWebsiteDataStore, named name: String) async -> [HTTPCookie] {
        await store.httpCookieStore.allCookies().filter { $0.name == name }
    }

    /// Waits until the page shows `url` and has stopped loading.
    private func waitForLoad(_ page: any BrowserPage, _ url: URL) async -> Bool {
        await browserWait { page.state.url == url && !page.state.isLoading }
    }

    /// Waits until the page's title is `title` (it can arrive just after the load finishes).
    private func waitForTitle(_ page: any BrowserPage, _ title: String) async -> Bool {
        await browserWait(upTo: .seconds(10)) { page.state.title == title }
    }

    /// The store opens when the first page needs it: a new account's store isn't in WebKit's list after the engine is
    /// made, only after its first page has loaded something.
    @Test(.timeLimit(.minutes(1))) func theStoreOpensWithTheFirstPage() async throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let workspaceID = try ULID.new()
        let id = try BrowserStoreID.uuid(forWorkspaceID: workspaceID)
        let engine = WebKitBrowserEngine(storeID: id)
        #expect(await !identifiers().contains(id), "No store before the first page")

        let page = try engine.makePage()
        page.load(server.url("/one"))
        #expect(await waitForLoad(page, server.url("/one")))
        #expect(await identifiers().contains(id), "The first page opened the account's store")

        engine.shutDown()
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa74", workspaceID: workspaceID))
        #expect(await !identifiers().contains(id))
    }

    /// Raw SHA-256 bytes are a valid identifier to WebKit (it refuses only all zeros): a store is made under it, shows in
    /// WebKit's list, and the Browser's cleanup removes it.
    @Test(.timeLimit(.minutes(1))) func theDerivedIdentifierIsAcceptedByWebKit() async throws {
        let workspaceID = try ULID.new()
        let id = try BrowserStoreID.uuid(forWorkspaceID: workspaceID)
        do {
            let store = WKWebsiteDataStore(forIdentifier: id)
            #expect(store.identifier == id)
            #expect(store.isPersistent)
            let cookie = try #require(HTTPCookie(properties: [.name: "isa74", .value: "accepted", .domain: "example.test", .path: "/", .expires: Date().addingTimeInterval(3_600)]))
            await store.httpCookieStore.setCookie(cookie)
            #expect(await cookies(in: store, named: "isa74").count == 1)
        }
        #expect(await identifiers().contains(id))

        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa74", workspaceID: workspaceID))
        #expect(await !identifiers().contains(id))
    }

    /// The spec's isolation proof, through the module's own engine for both accounts: a cookie a page sets for account A
    /// is in A's store, B's page on the same site isn't sent it, and it is in neither B's store nor WebKit's shared
    /// default store.
    @Test(.timeLimit(.minutes(1))) func twoAccountsDoNotShareCookies() async throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let workspaceA = try ULID.new()
        let workspaceB = try ULID.new()
        let idA = try BrowserStoreID.uuid(forWorkspaceID: workspaceA)
        let idB = try BrowserStoreID.uuid(forWorkspaceID: workspaceB)
        let name = "isa74_\(UUID().uuidString.prefix(8))"
        let engineA = WebKitBrowserEngine(storeID: idA)
        let engineB = WebKitBrowserEngine(storeID: idB)

        let pageA = try engineA.makePage()
        let setCookie = server.url("/set-cookie?name=\(name)&value=account-a")
        pageA.load(setCookie)
        #expect(await waitForLoad(pageA, setCookie), "A's page loaded")

        // B's page asks the same site to show the cookies it was sent; B's store is new, so it was sent none.
        let pageB = try engineB.makePage()
        let showCookie = server.url("/show-cookie")
        pageB.load(showCookie)
        #expect(await waitForLoad(pageB, showCookie), "B's page loaded")
        #expect(await waitForTitle(pageB, "Cookie: none"), "B's page wasn't sent A's cookie: \(pageB.state.title)")
        #expect(await identifiers().isSuperset(of: [idA, idB]), "Each engine opened its own account's store")

        // Scoped: a store object this test still held would keep the store "in use", and the cleanup below would fail.
        do {
            let storeA = WKWebsiteDataStore(forIdentifier: idA)
            let storeB = WKWebsiteDataStore(forIdentifier: idB)
            #expect(await cookies(in: storeA, named: name).map(\.value) == ["account-a"], "A's store has A's cookie")
            #expect(await cookies(in: storeB, named: name).isEmpty, "B's store doesn't")
            // Only this test's new cookie is checked; whatever else the shared stores hold doesn't matter here.
            #expect(await cookies(in: .default(), named: name).isEmpty, "Nor does the shared default store")
            #expect(HTTPCookieStorage.shared.cookies?.contains { $0.name == name } != true, "Nor the app's own cookie jar")
        }

        engineA.shutDown()
        engineB.shutDown()
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_a", workspaceID: workspaceA))
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_b", workspaceID: workspaceB))
        let left = await identifiers()
        #expect(!left.contains(idA) && !left.contains(idB))
    }

    /// The cleanup runs right after `stop()`, when the page's web view was only just let go: its retries wait that out.
    @Test(.timeLimit(.minutes(1))) func theCleanupRemovesTheStoreRightAfterTheEngineShutsDown() async throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let workspaceID = try ULID.new()
        let id = try BrowserStoreID.uuid(forWorkspaceID: workspaceID)
        let engine = WebKitBrowserEngine(storeID: id)
        let page = try engine.makePage()
        page.load(server.url("/one"))
        #expect(await waitForLoad(page, server.url("/one")))
        #expect(await identifiers().contains(id))

        engine.shutDown()
        #expect(page.hostView == nil, "Shutting down closed the page")
        #expect(throws: BrowserEngineError.shutDown) { try engine.makePage() }
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa74", workspaceID: workspaceID))
        #expect(await !identifiers().contains(id))
    }

    /// Found while writing these tests: WebKit treats a store as "in use" while any `WKWebsiteDataStore` object for it is
    /// alive, not only a web view. A store still held after every retry fails the cleanup with the data-free
    /// `storeStillInUse` (the shell then tells the user to clear again), and the next run, once it is let go, removes it.
    @Test(.timeLimit(.minutes(1))) func aStoreStillHeldFailsTheCleanupAndTheNextRunRemovesIt() async throws {
        let workspaceID = try ULID.new()
        let id = try BrowserStoreID.uuid(forWorkspaceID: workspaceID)
        let account = AccountContext(workosUserID: "user_isa74", workspaceID: workspaceID)
        var held: WKWebsiteDataStore? = WKWebsiteDataStore(forIdentifier: id)
        let cookie = try #require(HTTPCookie(properties: [.name: "isa74", .value: "held", .domain: "example.test", .path: "/", .expires: Date().addingTimeInterval(3_600)]))
        await held?.httpCookieStore.setCookie(cookie)

        await #expect(throws: BrowserCleanupError.storeStillInUse) { try await BrowserModule.cleanupExternalData(account) }
        #expect(await identifiers().contains(id))

        held = nil
        try await BrowserModule.cleanupExternalData(account)
        #expect(await !identifiers().contains(id))
    }

    /// Clear Data and the erase run the cleanup again and again: a store that is already gone is success.
    @Test(.timeLimit(.minutes(1))) func removingAStoreThatDoesNotExistSucceeds() async throws {
        let workspaceID = try ULID.new()
        let account = AccountContext(workosUserID: "user_isa74", workspaceID: workspaceID)
        try await BrowserModule.cleanupExternalData(account)
        try await BrowserModule.cleanupExternalData(account)
        #expect(await !identifiers().contains(try BrowserStoreID.uuid(forWorkspaceID: workspaceID)))
    }

    /// The web view runs on the account's store, with the page's delegate as both its UI and navigation delegate: the one
    /// that denies the camera and microphone and reloads after the web content process ends. Ending that process on
    /// purpose isn't public API, so the reload itself is unit-tested on the page (`WebKitBrowserPageTests`).
    @Test(.timeLimit(.minutes(1))) func theWebViewUsesTheAccountsStoreAndThePagesOwnDelegate() async throws {
        let workspaceID = try ULID.new()
        let engine = WebKitBrowserEngine(storeID: try BrowserStoreID.uuid(forWorkspaceID: workspaceID))
        let page = try #require(try engine.makePage() as? WebKitBrowserPage)
        do {
            // Scoped, so the test's own reference doesn't keep the web view (and the store) alive for the cleanup.
            let webView = try #require(page.webView as? WKWebView)
            let delegate = try #require(webView.uiDelegate as? WebKitPageDelegate)
            #expect(webView.navigationDelegate === delegate)
            #expect(delegate.page === page)
            #expect(webView.configuration.websiteDataStore.identifier == (try BrowserStoreID.uuid(forWorkspaceID: workspaceID)))

            engine.shutDown()
            #expect(page.webView == nil)
            // Something (here, this test) still holds the closed web view: its delegates are still there.
            #expect(webView.uiDelegate === delegate, "The delegate is never taken from a live web view")
            #expect(webView.navigationDelegate === delegate)
        }
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa74", workspaceID: workspaceID))
    }

    /// ISA-75: a tab whose web view a memory warning let go comes back with WebKit's own history (`interactionState`): the
    /// page it showed, and Back to the one before.
    @Test(.timeLimit(.minutes(1))) func aTabLetGoComesBackWithItsHistory() async throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("isa75-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let repository = SQLiteBrowserTabRepository(directory: folder)
        try await repository.open()
        let workspaceID = try ULID.new()
        let engine = WebKitBrowserEngine(storeID: try BrowserStoreID.uuid(forWorkspaceID: workspaceID))
        let model = BrowserScreenModel(engine: engine, writer: BrowserTabWriter(repository: repository), shell: ShellInteraction(setBadge: { _ in }, returnHome: {}))
        await model.load()
        model.preparePage()
        let first = try #require(model.selectedTabID)
        for path in ["/one", "/two"] {
            model.addressDraft = server.url(path).absoluteString
            model.submitAddress()
            #expect(await waitForLoad(try #require(model.page), server.url(path)))
        }
        model.openTab()
        model.releaseHiddenPages()
        #expect(model.tabs.first { $0.id == first }?.page == nil, "The hidden tab's web view went")

        model.selectTab(id: first)
        let restored = try #require(model.page)
        #expect(await waitForLoad(restored, server.url("/two")))
        #expect(restored.state.canGoBack)
        model.goBack()
        #expect(await waitForLoad(restored, server.url("/one")))

        await model.flush()
        model.close()
        engine.shutDown()
        await repository.close()
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa75", workspaceID: workspaceID))
    }

    /// Found by a simulator probe: when the page let go of its delegate in `close()`, a web view whose `about:blank` load
    /// was still deciding sometimes never finished it, so WebKit never freed the web view and the store stayed "in use"
    /// for good (5 of 16 closes). The web view now keeps its own delegate; every close here must let the store go.
    @Test(.timeLimit(.minutes(1))) func everyCloseLetsTheStoreGo() async throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        for _ in 0..<12 {
            let workspaceID = try ULID.new()
            let engine = WebKitBrowserEngine(storeID: try BrowserStoreID.uuid(forWorkspaceID: workspaceID))
            let page = try engine.makePage()
            page.load(server.url("/one"))
            #expect(await waitForLoad(page, server.url("/one")))
            engine.shutDown()
            try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa74", workspaceID: workspaceID))
        }
    }
}

extension BrowserWebKitStoreTests {
    /// The settings every web view the engine makes carries.
    /// - ISA-86: the shell owns the edge swipes (left is Back, right is forward), so the web view's own back and forward
    ///   swipes stay off and never compete with them for the same swipe.
    /// - ISA-89: videos play inside the page (the iPhone default opens every one full screen), and a muted video may
    ///   start on its own, from `BrowserPolicy`.
    @Test(.timeLimit(.minutes(1))) func theWebViewLeavesItsOwnSwipesOffAndPlaysVideosInThePage() async throws {
        let workspaceID = try ULID.new()
        let engine = WebKitBrowserEngine(storeID: try BrowserStoreID.uuid(forWorkspaceID: workspaceID))
        // In a block of its own, so nothing here still holds the web view (and with it the store) at the cleanup below.
        do {
            let page = try engine.makePage()
            let webView = try #require(page.hostView as? WKWebView)
            #expect(!webView.allowsBackForwardNavigationGestures)
            #expect(webView.configuration.allowsInlineMediaPlayback)
            #expect(webView.configuration.mediaTypesRequiringUserActionForPlayback == .audio)
        }

        engine.shutDown()
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa86", workspaceID: workspaceID))
    }

    /// ISA-92: a VPN page is on a store that has the proxy, in Lockdown Mode; a regular page has neither. A renewed login
    /// reaches the store that is already open.
    @Test(.timeLimit(.minutes(1))) func aVPNPageHasTheProxyAndLockdownModeAndARegularPageHasNeither() async throws {
        let workspaceID = try ULID.new()
        let regular = WebKitBrowserEngine(storeID: try BrowserStoreID.uuid(forWorkspaceID: workspaceID))
        let vpn = WebKitBrowserEngine(storeID: try BrowserStoreID.uuid(forWorkspaceID: workspaceID, vpn: true), isVPN: true)
        try await vpn.prepare()
        vpn.use(vpnLogin("one"))
        // In a block of its own, so nothing here still holds a web view (and with it a store) at the cleanup below.
        do {
            let page = try regular.makePage()
            let webView = try #require(page.hostView as? WKWebView)
            #expect(webView.configuration.websiteDataStore.proxyConfigurations.isEmpty)
            #expect(!webView.configuration.defaultWebpagePreferences.isLockdownModeEnabled)

            let vpnPage = try vpn.makePage()
            let vpnWebView = try #require(vpnPage.hostView as? WKWebView)
            #expect(vpnWebView.configuration.defaultWebpagePreferences.isLockdownModeEnabled)
            #expect(!vpnWebView.allowsLinkPreview, "iOS loads a preview outside the proxy")
            #expect(vpnWebView.configuration.websiteDataStore.identifier == vpn.storeID)
            #expect(vpnWebView.configuration.websiteDataStore.proxyConfigurations.count == 1)
            vpn.use(vpnLogin("two"))
            #expect(vpnWebView.configuration.websiteDataStore.proxyConfigurations.count == 1)
        }
        regular.shutDown()
        vpn.shutDown()
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa92", workspaceID: workspaceID))
    }

    /// ISA-92: WebKit sends requests for the phone's own addresses around the store's proxy, so a VPN page must not load
    /// them at all. The proxy here is dead, so anything that arrives came directly.
    @Test(.timeLimit(.minutes(1)), arguments: ["127.0.0.1", "user@127.0.0.1", "2130706433"]) func aVPNPageCantReachThePhoneItself(_ host: String) async throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let workspaceID = try ULID.new()
        let vpn = WebKitBrowserEngine(storeID: try BrowserStoreID.uuid(forWorkspaceID: workspaceID, vpn: true), isVPN: true)
        try await vpn.prepare()
        vpn.use(vpnLogin("one"))
        do {
            let page = try vpn.makePage()
            var failed = false
            page.onEvent = { if case .failed = $0 { failed = true } }
            page.load(try #require(URL(string: "http://\(host):\(server.port)/one")))
            #expect(await browserWait { failed || page.state.title == "Page one" })
            #expect(failed && page.state.title != "Page one")
        }
        vpn.shutDown()
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa92", workspaceID: workspaceID))
    }

    /// ISA-92: Clear Data and the account erase remove the VPN store too, after a page used it through a proxy (here one
    /// that refuses the connection, so nothing leaves the simulator).
    @Test(.timeLimit(.minutes(1))) func theCleanupRemovesAVPNStoreAPageHasUsed() async throws {
        let workspaceID = try ULID.new()
        let vpn = WebKitBrowserEngine(storeID: try BrowserStoreID.uuid(forWorkspaceID: workspaceID, vpn: true), isVPN: true)
        try await vpn.prepare()
        vpn.use(vpnLogin("one"))
        let page = try vpn.makePage()
        var failed = false
        page.onEvent = { if case .failed = $0 { failed = true } }
        page.load(try #require(URL(string: "http://example.test/")))
        #expect(await browserWait { failed }, "The dead proxy failed the load")
        do {
            let store = WKWebsiteDataStore(forIdentifier: vpn.storeID)
            let cookie = try #require(HTTPCookie(properties: [.name: "isa92", .value: "kept", .domain: "example.test", .path: "/", .expires: Date().addingTimeInterval(3_600)]))
            await store.httpCookieStore.setCookie(cookie)
            #expect(await cookies(in: store, named: "isa92").count == 1)
        }
        #expect(await identifiers().contains(vpn.storeID))

        vpn.shutDown()
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa92", workspaceID: workspaceID))
        #expect(await !identifiers().contains(vpn.storeID))
    }

    private func vpnLogin(_ password: String) -> BrowserProxy {
        BrowserProxy(host: "127.0.0.1", port: 1, username: "phone", password: password, expiresAt: .distantFuture, region: "")
    }

    /// ISA-86: Back from a tab's first page shows its home screen and keeps the real page alive with what it showed;
    /// forward shows that same page again without loading anything.
    @Test(.timeLimit(.minutes(1))) func aTabSentHomeKeepsItsPageAndForwardShowsItAgain() async throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("isa86-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let repository = SQLiteBrowserTabRepository(directory: folder)
        try await repository.open()
        let workspaceID = try ULID.new()
        let engine = WebKitBrowserEngine(storeID: try BrowserStoreID.uuid(forWorkspaceID: workspaceID))
        let model = BrowserScreenModel(engine: engine, writer: BrowserTabWriter(repository: repository), shell: ShellInteraction(setBadge: { _ in }, returnHome: {}))
        await model.load()
        model.preparePage()
        #expect(model.isAtHome)
        model.addressDraft = server.url("/one").absoluteString
        model.submitAddress()
        let page = try #require(model.page)
        #expect(await waitForLoad(page, server.url("/one")))

        model.goBack()
        #expect(model.isAtHome)
        #expect(model.page === page, "The page stays alive at home")
        #expect(model.canGoForward)

        model.goForward()
        #expect(!model.isAtHome)
        #expect(model.page === page)
        #expect(!page.state.isLoading, "Nothing loads: the page was there all along")
        #expect(page.state.url == server.url("/one"))
        #expect(!page.state.canGoForward)

        await model.flush()
        model.close()
        engine.shutDown()
        await repository.close()
        try await BrowserModule.cleanupExternalData(AccountContext(workosUserID: "user_isa86", workspaceID: workspaceID))
    }
}
