import Foundation
import SwiftUI
import ModuleKit

/// A web browser with one tab (ISA-74, B1). Each account browses on its own persistent WebKit data store, derived from its
/// workspace ID (`BrowserStoreID`), so cookies and logins are never shared between accounts. The store lives with WebKit,
/// outside the module's storage root, so the entry carries `cleanupExternalData`. Ships in Release. See AUTHORING.md.
///
/// Clear Data: the shell stops the module, then runs the cleanup, then starts the module again. If the removal fails (the
/// shell tells the user to clear again), the restarted module opens the same store the next time a page needs it, so the
/// old cookies come back until a later Clear Data removes it. That is the shell's contract for external data: the user's
/// next Clear Data or the account's erase retries it.
public final class BrowserModule: ShellModule {
    public static let descriptor = ModuleDescriptor(
        // Permanent: it names the module's storage folder and its rows in the shell database. Never change or reuse it.
        id: ModuleID("core.browser"),
        displayName: "Browser",
        systemImage: "globe",
        releaseVersion: "1.0.0",
        // Nothing is kept under the storage root yet; B2 adds its tabs file at this version.
        storageSchemaVersion: 1,
        enabledByDefault: true
    )

    /// Removes the account's WebKit store. Runs on Clear Data (after `stop()`) and on account erase (with every module
    /// stopped), and may run any number of times: a store that is already gone is success.
    public static let cleanupExternalData: @Sendable (AccountContext) async throws -> Void = { account in
        try await BrowserStoreCleanup(stores: WebKitBrowserStores()).run(for: account)
    }

    private let context: ModuleContext
    /// The account's engine, or nil when the workspace ID isn't a ULID and so names no store; `start()` then fails.
    let engine: (any BrowserEngine)?
    /// The screen's state, in the instance so a PIN lock keeps the page and its history. A model let go (a new session
    /// replaced it, or `stop()`) closes its page, which lets the web view go.
    let screen: SessionScreenModel<BrowserScreenModel>

    /// Builds nothing heavy and touches no files: the host builds one instance per start attempt. Deriving the store ID is
    /// pure and cheap; the engine opens the store only when the first page needs it.
    public convenience init(context: ModuleContext) {
        let storeID = try? BrowserStoreID.uuid(forWorkspaceID: context.account.workspaceID)
        self.init(context: context, engine: storeID.map { WebKitBrowserEngine(storeID: $0) })
    }

    /// `engine` is for tests, which pass a fake.
    init(context: ModuleContext, engine: (any BrowserEngine)?) {
        self.context = context
        self.engine = engine
        screen = SessionScreenModel(make: { _ in BrowserScreenModel(engine: engine) }, willDrop: { model in model.close() })
    }

    /// Fails when the account's store can't be named. The store itself opens when the first page needs it.
    public func start() async throws {
        guard engine != nil else { throw BrowserStoreIDError.invalidWorkspaceID }
        context.logger.info("Browser started")
    }

    /// Closes the page (its model's `willDrop`), then shuts the engine down, which lets the store go so the cleanup can
    /// remove it. Safe without a start, after a failed one, and when repeated.
    public func stop() async {
        await screen.drop()
        await engine?.shutDown()
        context.logger.info("Browser stopped")
    }

    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(BrowserView(model: screen.model(for: session)))
    }
}
