import Foundation
import Network
import WebKit

/// Makes pages on the account's own persistent `WKWebsiteDataStore`. The store is opened the first time a page needs it,
/// on the main actor (WebKit's types are main-actor only), so an account that never opens the Browser gets no store, and
/// `init` stays cheap enough for the module's nonisolated `init`. Every page's configuration uses this store; the shared
/// `.default()` store and `.nonPersistent()` are never used, so accounts never share cookies or logins.
///
/// A VPN engine (ISA-92) is on the account's VPN store. Its store gets the proxy before its first page is made, and its
/// pages run in Lockdown Mode, which takes WebRTC and WebTransport away: both would go around the proxy. Content rules
/// (`BrowserPolicy.vpnContentRules`) stop what else would.
@MainActor final class WebKitBrowserEngine: BrowserVPNEngine {
    let storeID: UUID
    let isVPN: Bool
    private var proxy: ProxyConfiguration?
    private var contentRules: WKContentRuleList?
    private var store: WKWebsiteDataStore?
    private var pages: [WeakPage] = []
    private var isShutDown = false

    /// Nonisolated, so the module's nonisolated `init` can build it; it only keeps the identifier.
    nonisolated init(storeID: UUID, isVPN: Bool = false) {
        self.storeID = storeID
        self.isVPN = isVPN
    }

    func prepare() async throws {
        guard isVPN, contentRules == nil else { return }
        contentRules = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "browser-vpn", encodedContentRuleList: BrowserPolicy.vpnContentRules)
    }

    func use(_ proxy: BrowserProxy) {
        guard isVPN, !isShutDown else { return }
        let configuration = Self.configuration(for: proxy)
        self.proxy = configuration
        store?.proxyConfigurations = [configuration]
    }

    static func configuration(for proxy: BrowserProxy) -> ProxyConfiguration {
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(proxy.host), port: NWEndpoint.Port(rawValue: proxy.port) ?? .https)
        var configuration = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: NWProtocolTLS.Options())
        // The default, said out loud: a proxy that can't be reached never means going direct.
        configuration.allowFailover = false
        configuration.applyCredential(username: proxy.username, password: proxy.password)
        return configuration
    }

    func makePage() throws -> any BrowserPage {
        guard !isShutDown else { throw BrowserEngineError.shutDown }
        guard !isVPN || (proxy != nil && contentRules != nil) else { throw BrowserEngineError.noProxy }
        let store = self.store ?? WKWebsiteDataStore(forIdentifier: storeID)
        if let proxy { store.proxyConfigurations = [proxy] }
        self.store = store
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        if isVPN { configuration.defaultWebpagePreferences.isLockdownModeEnabled = true }
        if let contentRules { configuration.userContentController.add(contentRules) }
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = BrowserPolicy.playsVideoInline
        #endif
        configuration.mediaTypesRequiringUserActionForPlayback = BrowserPolicy.mediaRequiringUserAction
        let page = WebKitBrowserPage.make(configuration: configuration, isVPN: isVPN)
        pages.removeAll { $0.page == nil }
        pages.append(WeakPage(page: page))
        return page
    }

    func shutDown() {
        isShutDown = true
        for entry in pages { entry.page?.close() }
        pages = []
        store = nil
    }

    private struct WeakPage {
        weak var page: WebKitBrowserPage?
    }
}
