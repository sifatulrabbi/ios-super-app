import Foundation
import SwiftUI
import ModuleKit
import Synchronization

/// A web browser (ISA-74, B1; tabs ISA-75, B2). Each account browses on its own persistent WebKit data stores, one for
/// the regular internet and one for the VPN (ISA-92), derived from its workspace ID (`BrowserStoreID`), so cookies and
/// logins are never shared between accounts or between the two. The stores live with WebKit, outside the module's storage
/// root, so the entry carries `cleanupExternalData`. Every tab lives inside the module's one shell session, in one
/// `BrowserScreenModel`; the tabs are saved in `browser.sqlite` under the storage root.
/// Ships in Release. See AUTHORING.md.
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
        // Equal to the tabs file's `PRAGMA user_version` (`BrowserSchema.version`). B1 kept nothing under the storage root,
        // so B2's tabs file (ISA-75) starts at this version with no migration. Bump both together, with a step.
        storageSchemaVersion: 1,
        enabledByDefault: true
    )

    /// Removes the account's two WebKit stores. Runs on Clear Data (after `stop()`) and on account erase (with every module
    /// stopped), and may run any number of times: a store that is already gone is success.
    public static let cleanupExternalData: @Sendable (AccountContext) async throws -> Void = { account in
        try await BrowserStoreCleanup(stores: WebKitBrowserStores()).run(for: account)
    }

    private let context: ModuleContext
    /// The account's engine for the regular internet, or nil when the workspace ID isn't a ULID and so names no store;
    /// `start()` then fails.
    let engine: (any BrowserEngine)?
    /// The regular internet or the VPN (ISA-92): what the screen really makes pages with.
    let connection: BrowserConnection
    /// Follows the VPN setting while the module runs, and the connect a start or a switch began.
    private let following = Mutex<[Task<Void, Never>]>([])
    /// The tabs file. Internal so tests can see it opened and closed.
    let repository: any BrowserTabRepository
    /// The one writer every screen model saves through, so a model made after a Recents close reads what the closed one
    /// saved, and a model a new session replaced can't write over the new one's tabs.
    let tabWriter: BrowserTabWriter
    /// The screen's state, in the instance so a PIN lock keeps every tab, its page, and its history. A model let go (a
    /// Recents close, a new session, or `stop()`) first saves its tabs, then closes every page, which lets the web views
    /// go. The saved tabs stay: a Recents close frees memory only.
    let screen: SessionScreenModel<BrowserScreenModel>

    /// Builds nothing heavy and touches no files: the host builds one instance per start attempt. Deriving the store ID is
    /// pure and cheap; the engine opens the store only when the first page needs it, and the tabs file opens in `start()`.
    /// `proxies` gets the account its VPN proxy; without one the VPN is never available.
    public convenience init(context: ModuleContext, proxies: (any BrowserProxyProvider)? = nil) {
        let storeID = try? BrowserStoreID.uuid(forWorkspaceID: context.account.workspaceID)
        let vpnStoreID = try? BrowserStoreID.uuid(forWorkspaceID: context.account.workspaceID, vpn: true)
        self.init(
            context: context,
            engine: storeID.map { WebKitBrowserEngine(storeID: $0) },
            vpnEngine: vpnStoreID.map { WebKitBrowserEngine(storeID: $0, isVPN: true) },
            proxies: proxies,
            repository: SQLiteBrowserTabRepository(directory: context.storage.rootURL, logger: context.logger)
        )
    }

    /// `engine`, `repository`, `liveLimit` and `tabLimit` are for tests, which pass fakes and small limits.
    init(
        context: ModuleContext,
        engine: (any BrowserEngine)?,
        vpnEngine: (any BrowserVPNEngine)? = nil,
        proxies: (any BrowserProxyProvider)? = nil,
        repository: any BrowserTabRepository,
        liveLimit: Int = BrowserScreenModel.defaultLiveLimit,
        tabLimit: Int = BrowserScreenModel.defaultTabLimit
    ) {
        self.context = context
        self.engine = engine
        let connection = BrowserConnection(direct: engine, vpn: vpnEngine, proxies: proxies)
        self.connection = connection
        self.repository = repository
        let logger = context.logger
        let writer = BrowserTabWriter(repository: repository, reportSaveFailure: { error in logger.error(BrowserTabWriter.saveFailureMessage(error)) })
        tabWriter = writer
        let shell = context.shell
        let settings = context.settings
        screen = SessionScreenModel(
            make: { _ in BrowserScreenModel(engine: connection, writer: writer, shell: shell, connection: connection, useRegularInternet: {
                do {
                    try await settings.update(BrowserSettings.self) { $0.vpnEnabled = false }
                } catch {
                    logger.error("Turning the VPN off could not be saved")
                }
            }, liveLimit: liveLimit, tabLimit: tabLimit) },
            willDrop: { model in
                await model.flush()
                model.close()
            }
        )
    }

    /// Fails when the account's store can't be named, or when the tabs file can't be read (a newer build's, say), which is
    /// then left exactly as it was. The WebKit store itself opens when the first page needs it.
    public func start() async throws {
        guard engine != nil else { throw BrowserStoreIDError.invalidWorkspaceID }
        try await repository.open()
        // Listening before reading, so a change in between isn't missed.
        let changes = context.settings.changes(BrowserSettings.self)
        let vpnOn = try await context.settings.value(BrowserSettings.self).vpnEnabled
        try Task.checkCancellation()
        // Set before the start ends, so no page is ever made the wrong way; connecting must not hold the start back.
        await connection.setVPN(vpnOn)
        follow(changes)
        context.logger.info("Browser started")
    }

    /// Saves the tabs and closes every page (its model's `willDrop`), then shuts the engine down, which lets the store go so
    /// the cleanup can remove it, then closes the tabs file. Safe without a start, after a failed one, and when repeated.
    public func stop() async {
        for task in following.withLock({ tasks in defer { tasks = [] }; return tasks }) { task.cancel() }
        await screen.drop()
        await connection.shutDown()
        await repository.close()
        context.logger.info("Browser stopped")
    }

    private func follow(_ changes: AsyncStream<BrowserSettings.Value>) {
        let (screen, connection) = (screen, connection)
        let watching = Task { @MainActor in
            // Connecting runs beside this loop, so turning the VPN off never waits for the network.
            var connecting = Task { await Self.connect(connection, screen) }
            for await value in changes {
                guard value.vpnEnabled != connection.isVPNOn else { continue }
                connecting.cancel()
                screen.current?.releaseAllPages()
                connection.setVPN(value.vpnEnabled)
                connecting = Task { await Self.connect(connection, screen) }
            }
            connecting.cancel()
        }
        following.withLock { $0 = [watching] }
    }

    /// Connects the VPN if it is on and isn't connected, then shows the selected tab.
    @MainActor private static func connect(_ connection: BrowserConnection, _ screen: SessionScreenModel<BrowserScreenModel>) async {
        await connection.connect()
        screen.current?.preparePage()
    }

    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(BrowserView(model: screen.model(for: session)))
    }
}

extension BrowserModule: ShellModuleLifecycle {
    /// iOS may end the app at any moment after this, so every change handed to the writer is written now. A stop cancels
    /// this hook, but the flush doesn't return early: it waits for the write in progress (one small transaction), so the
    /// stop's `close()` of the file comes only after it.
    public func appDidEnterBackground() async {
        await Self.flush(screen, tabWriter)
    }

    /// The network may have changed: a VPN that couldn't connect tries again, and a connected one is checked. Neither is
    /// waited for: the host cuts a hook short after 5 s, and a connect may take longer. `stop()` ends both.
    public func appWillEnterForeground() async {
        let (screen, connection) = (screen, connection)
        await connection.check()
        let connecting = Task { await Self.connect(connection, screen) }
        following.withLock { $0.append(connecting) }
    }

    /// Every page but the selected tab's is let go; each keeps its history in memory for when it is shown again.
    public func didReceiveMemoryWarning() async {
        await Self.releaseHiddenPages(screen)
    }

    /// A session closed in Recents is let go now: its `willDrop` saves the tabs and closes every page. The saved tabs stay,
    /// so the next opening shows them again.
    public func sessionDidClose(_ sessionID: String) async {
        await screen.close(sessionID: sessionID)
    }

    @MainActor private static func flush(_ screen: SessionScreenModel<BrowserScreenModel>, _ writer: BrowserTabWriter) async {
        if let model = screen.current { await model.flush() } else { await writer.flush() }
    }

    @MainActor private static func releaseHiddenPages(_ screen: SessionScreenModel<BrowserScreenModel>) {
        screen.current?.releaseHiddenPages()
    }
}

extension BrowserModule: ShellModuleSettingsUI {
    @MainActor public func makeSettingsView() -> AnyView {
        AnyView(BrowserSettingsView(model: BrowserSettingsModel(settings: context.settings, connection: connection)))
    }
}
