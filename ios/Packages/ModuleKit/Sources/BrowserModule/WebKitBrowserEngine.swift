import Foundation
import WebKit

/// Makes pages on the account's own persistent `WKWebsiteDataStore`. The store is opened the first time a page needs it,
/// on the main actor (WebKit's types are main-actor only), so an account that never opens the Browser gets no store, and
/// `init` stays cheap enough for the module's nonisolated `init`. Every page's configuration uses this store; the shared
/// `.default()` store and `.nonPersistent()` are never used, so accounts never share cookies or logins.
@MainActor final class WebKitBrowserEngine: BrowserEngine {
    let storeID: UUID
    private var store: WKWebsiteDataStore?
    private var pages: [WeakPage] = []
    private var isShutDown = false

    /// Nonisolated, so the module's nonisolated `init` can build it; it only keeps the identifier.
    nonisolated init(storeID: UUID) {
        self.storeID = storeID
    }

    func makePage() throws -> any BrowserPage {
        guard !isShutDown else { throw BrowserEngineError.shutDown }
        let store = self.store ?? WKWebsiteDataStore(forIdentifier: storeID)
        self.store = store
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = BrowserPolicy.playsVideoInline
        configuration.allowsPictureInPictureMediaPlayback = BrowserPolicy.allowsPictureInPicture
        #endif
        configuration.mediaTypesRequiringUserActionForPlayback = BrowserPolicy.mediaRequiringUserAction
        let page = WebKitBrowserPage.make(configuration: configuration)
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
