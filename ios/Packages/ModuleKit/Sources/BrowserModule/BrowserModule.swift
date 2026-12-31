import Foundation
import SwiftUI
import ModuleKit
import BrowserContracts

/// A web browser (ISA-74, B1; tabs ISA-75, B2). Each account browses on its own persistent WebKit data store, derived from
/// its workspace ID (`BrowserStoreID`), so cookies and logins are never shared between accounts. The store lives with
/// WebKit, outside the module's storage root, so the entry carries `cleanupExternalData`. Every tab lives inside the
/// module's one shell session, in one `BrowserScreenModel`; the tabs are saved in `browser.sqlite` under the storage root.
/// Audio and video play on when the user leaves the Browser (ISA-90), and audio, or a video in picture in picture, when the
/// user leaves the app: its start sets the app's audio session up for playback, and the app has the `audio` background
/// mode. Stopping the module closes every page, which ends its media.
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

    /// Removes the account's WebKit store. Runs on Clear Data (after `stop()`) and on account erase (with every module
    /// stopped), and may run any number of times: a store that is already gone is success.
    public static let cleanupExternalData: @Sendable (AccountContext) async throws -> Void = { account in
        try await BrowserStoreCleanup(stores: WebKitBrowserStores()).run(for: account)
    }

    let context: ModuleContext
    /// The account's engine, or nil when the workspace ID isn't a ULID and so names no store; `start()` then fails.
    let engine: (any BrowserEngine)?
    /// The tabs file. Internal so tests can see it opened and closed.
    let repository: any BrowserTabRepository
    /// The one writer every screen model saves through, so a model made after a Recents close reads what the closed one
    /// saved, and a model a new session replaced can't write over the new one's tabs.
    let tabWriter: BrowserTabWriter
    /// The screen's state, in the instance so a PIN lock keeps every tab, its page, and its history. A model let go (a
    /// Recents close, a new session, or `stop()`) first saves its tabs, then closes every page, which lets the web views
    /// go. The saved tabs stay: a Recents close frees memory only.
    let screen: SessionScreenModel<BrowserScreenModel>
    /// Sets the app's audio session up for playback (`BrowserAudioSession`); tests count it, or make it fail.
    private let setUpPlaybackAudio: @Sendable () throws -> Void
    /// The saved search engine, followed from `start()` to `stop()`; every screen model searches with it.
    let searchEngine = BrowserSearchEngineSetting()
    /// The handlers of every capability but OpenURL (ISA-106).
    let actions: BrowserActions

    /// Builds nothing heavy and touches no files: the host builds one instance per start attempt. Deriving the store ID is
    /// pure and cheap; the engine opens the store only when the first page needs it, and the tabs file opens in `start()`.
    public convenience init(context: ModuleContext) {
        let storeID = try? BrowserStoreID.uuid(forWorkspaceID: context.account.workspaceID)
        self.init(
            context: context,
            engine: storeID.map { WebKitBrowserEngine(storeID: $0) },
            repository: SQLiteBrowserTabRepository(directory: context.storage.rootURL, logger: context.logger)
        )
    }

    /// `engine`, `repository`, the limits and `setUpPlaybackAudio` are for tests, which pass fakes and small limits.
    init(
        context: ModuleContext,
        engine: (any BrowserEngine)?,
        repository: any BrowserTabRepository,
        liveLimit: Int = BrowserScreenModel.defaultLiveLimit,
        tabLimit: Int = BrowserScreenModel.defaultTabLimit,
        actionLimits: BrowserActions.Limits = BrowserActions.Limits(),
        setUpPlaybackAudio: @escaping @Sendable () throws -> Void = BrowserAudioSession.setUpForPlayback
    ) {
        self.context = context
        self.engine = engine
        self.repository = repository
        self.setUpPlaybackAudio = setUpPlaybackAudio
        let logger = context.logger
        let writer = BrowserTabWriter(repository: repository, reportSaveFailure: { error in logger.error(BrowserTabWriter.saveFailureMessage(error)) })
        tabWriter = writer
        let shell = context.shell
        let searchEngine = searchEngine
        screen = SessionScreenModel(
            make: { _ in
                BrowserScreenModel(engine: engine, writer: writer, shell: shell, liveLimit: liveLimit, tabLimit: tabLimit, searchEngine: { searchEngine.current })
            },
            willDrop: { model in
                await model.flush()
                model.close()
            }
        )
        actions = BrowserActions(screen: screen, shell: shell, tabWriter: writer, searchEngine: searchEngine, limits: actionLimits)
    }

    /// Fails when the account's store can't be named, or when the tabs file can't be read (a newer build's, say), which is
    /// then left exactly as it was. The WebKit store itself opens when the first page needs it. Then sets the audio session
    /// up for playback in the background (ISA-90); if that fails, the Browser still runs and its media stops in the
    /// background as before, so the failure is only logged (by the error's type).
    public func start() async throws {
        guard engine != nil else { throw BrowserStoreIDError.invalidWorkspaceID }
        try await repository.open()
        try Task.checkCancellation()
        do {
            try setUpPlaybackAudio()
        } catch {
            context.logger.error("Browser could not set up background playback: \(type(of: error))")
        }
        // Settings this build can't read (a newer build's) fail the start here, on Home, and are left as they were.
        try await searchEngine.start(following: context.settings)
        try Task.checkCancellation()
        // Last, after everything that can fail, so a failed start never offered it.
        let screen = screen
        let shell = context.shell
        try await context.capabilities.register(OpenURL.self) { input in
            try await Self.openURL(input, screen: screen, shell: shell)
        }
        try await registerActions(on: context.capabilities)
        context.logger.info("Browser started")
    }

    /// Saves the tabs and closes every page (its model's `willDrop`), then shuts the engine down, which lets the store go so
    /// the cleanup can remove it, then closes the tabs file. Safe without a start, after a failed one, and when repeated.
    public func stop() async {
        searchEngine.stop()
        await screen.drop()
        await engine?.shutDown()
        await repository.close()
        context.logger.info("Browser stopped")
    }

    /// The destination comes from the session each time: it belongs to this opening of the screen, not to the model.
    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(BrowserView(model: screen.model(for: session), destination: session.destination, opening: session.opening))
    }
}

extension BrowserModule: ShellModuleLifecycle {
    /// iOS may end the app at any moment after this, so every change handed to the writer is written now. A stop cancels
    /// this hook, but the flush doesn't return early: it waits for the write in progress (one small transaction), so the
    /// stop's `close()` of the file comes only after it.
    public func appDidEnterBackground() async {
        await Self.flush(screen, tabWriter)
    }

    /// A tab save that failed while the device was locked (the app keeps running then when a page plays, ISA-90) is
    /// written on the way back, when the file can be written again.
    public func appWillEnterForeground() async {
        await Self.flush(screen, tabWriter)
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
