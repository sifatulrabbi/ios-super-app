import Foundation
import Testing
import ModuleKit
import ModuleHost
import BrowserContracts
@testable import BrowserModule

/// What every module proves before it is registered, with a fake engine so no WebKit view is made, and (ISA-75) the tabs
/// file's place in start, stop and the lifecycle hooks.
@MainActor struct BrowserModuleTests {
    private let entry = ModuleEntry(descriptor: BrowserModule.descriptor, cleanupExternalData: BrowserModule.cleanupExternalData) { BrowserModule(context: $0) }
    private let one = URL(string: "http://127.0.0.1:8080/one")!
    private let two = URL(string: "http://127.0.0.1:8080/two")!

    private func makeModule(
        _ services: TestServices,
        workspaceID: String = BrowserStoreIDTests.workspaceA,
        repository: InMemoryBrowserTabRepository = InMemoryBrowserTabRepository()
    ) -> (BrowserModule, FakeBrowserEngine, InMemoryBrowserTabRepository) {
        let engine = FakeBrowserEngine()
        return (BrowserModule(context: services.context(workspaceID: workspaceID), engine: engine, repository: repository), engine, repository)
    }

    /// The module's model for session S1, loaded and showing its selected tab.
    private func shownModel(_ module: BrowserModule) async throws -> BrowserScreenModel {
        _ = module.makeRootView(session: ModuleSession(id: "S1"))
        let model = try #require(module.screen.current)
        await model.load()
        model.preparePage()
        return model
    }

    @Test func descriptorPassesTheRegistry() throws {
        let registry = try ModuleRegistry([entry])
        #expect(registry.descriptors == [BrowserModule.descriptor])
        #expect(BrowserModule.descriptor.id == ModuleID("core.browser"))
        #expect(BrowserModule.descriptor.storageSchemaVersion == 1)
        #expect(BrowserModule.descriptor.enabledByDefault)
    }

    /// The real module, with its real (WebKit) engine and tabs file: starting opens no WebKit store, so this runs without
    /// WebKit doing anything.
    @Test(.timeLimit(.minutes(1))) func aRealHostStartsItToReady() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: TemporaryWorkspace())
        #expect(await eventually { host.health(BrowserModule.descriptor.id) == .ready })
        await host.stopAll()
    }

    @Test(.timeLimit(.minutes(1))) func aRealHostFailsItsStartForAWorkspaceIDThatIsNotAULID() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: TemporaryWorkspace(workspaceID: "not-a-ulid"))
        #expect(await eventually {
            if case .failed = host.health(BrowserModule.descriptor.id) { return true }
            return false
        })
        await host.stopAll()
    }

    /// The store ID is derived in `init` (pure); a workspace ID that names no store gets no engine, and `start()` is where
    /// that fails, so it shows on Home with Retry.
    @Test(.timeLimit(.minutes(1))) func anInvalidWorkspaceIDFailsTheStart() async throws {
        let services = try TestServices()
        let module = BrowserModule(context: services.context(workspaceID: "01j9zq3m6v8x0b2c4d5e6f7g8"))
        #expect(module.engine == nil)
        await #expect(throws: BrowserStoreIDError.invalidWorkspaceID) { try await module.start() }
        await module.stop()
    }

    @Test func aLowercaseWorkspaceIDNamesTheSameStore() throws {
        let services = try TestServices()
        let module = BrowserModule(context: services.context(workspaceID: BrowserStoreIDTests.workspaceA.lowercased()))
        let engine = try #require(module.engine as? WebKitBrowserEngine)
        #expect(engine.storeID == UUID(uuidString: "D1D34229-EEEB-B778-6776-E76FF20FDF64"))
    }

    /// The real module: its start makes the tabs file and nothing else, registers its capabilities, and prompts for nothing.
    @Test(.timeLimit(.minutes(1))) func startMakesOnlyTheTabsFileRegistersItsCapabilitiesAndPromptsForNothing() async throws {
        let services = try TestServices()
        let module = BrowserModule(context: services.context())
        #expect(try FileManager.default.contentsOfDirectory(atPath: services.root.path).isEmpty, "init touches no files")
        try await module.start()
        #expect(try FileManager.default.contentsOfDirectory(atPath: services.root.path) == [BrowserSchema.fileName])
        #expect(Set(services.capabilities.registered) == [OpenURL.id, ListTabs.id, SearchWeb.id, NavigateTab.id, GoBack.id, ReadPage.id, ScreenshotPage.id, ClickElement.id, TypeText.id])
        #expect(services.capabilities.registered.count == 9)
        #expect(services.permissions.promptCount == 0)
        #expect(services.notifications.posted == 0)
        await module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func startMakesNoPageUntilTheScreenNeedsOne() async throws {
        let services = try TestServices()
        let (module, engine, repository) = makeModule(services)
        try await module.start()
        #expect(repository.isOpen)
        #expect(engine.pages.isEmpty, "No page (and so no store) until the screen needs one")
        await module.stop()
    }

    /// A tabs file this build can't read (a newer build's, or bytes that aren't SQLite) fails the start, on Home with
    /// Retry and Clear Data, and is left exactly as it was.
    @Test(.timeLimit(.minutes(1))) func anUnreadableTabsFileFailsTheStartAndIsLeftAsItWas() async throws {
        let services = try TestServices()
        let file = services.root.appendingPathComponent(BrowserSchema.fileName)
        let garbage = Data(String(repeating: "not a database ", count: 100).utf8)
        try garbage.write(to: file)
        let module = BrowserModule(context: services.context())

        await #expect(throws: (any Error).self) { try await module.start() }
        await module.stop()

        #expect(try Data(contentsOf: file) == garbage)
    }

    /// The host calls `stop()` after a start that threw, timed out, or was cancelled, and it must be safe to repeat.
    @Test(.timeLimit(.minutes(1))) func stopIsSafeWithoutAStartAfterAFailedStartAndWhenRepeated() async throws {
        let services = try TestServices()
        let (module, engine, repository) = makeModule(services)
        await module.stop()
        await module.stop()
        #expect(engine.shutDownCount == 2)
        #expect(repository.isClosed)

        let failed = BrowserModule(context: services.context(workspaceID: "nope"))
        await #expect(throws: BrowserStoreIDError.invalidWorkspaceID) { try await failed.start() }
        await failed.stop()
        await failed.stop()

        let unreadable = InMemoryBrowserTabRepository()
        unreadable.failOpen()
        let (failedOpen, _, _) = makeModule(services, repository: unreadable)
        await #expect(throws: BrowserTabRepositoryError.unsupportedSchema(found: 9)) { try await failedOpen.start() }
        await failedOpen.stop()
        await failedOpen.stop()
    }

    /// Stop saves the tabs, then closes every tab's page through the model, then shuts the engine down (so nothing holds
    /// the WebKit store the cleanup may remove next), then closes the tabs file. Every way the shell ends the Browser's run
    /// (sign-out, erase, Clear Data, turning it off) is a stop, and closing a page ends its media (ISA-90; see
    /// `WebKitBrowserPageTests`), so nothing keeps playing after it.
    @Test(.timeLimit(.minutes(1))) func stopSavesClosesEveryPageThenShutsDownTheEngineThenClosesTheFile() async throws {
        let services = try TestServices()
        let saved = SavedTabs(tabs: [SavedTab(id: "01J9ZQ3M6V8X0B2C4D5E6F7G8A", url: one, title: "One"), SavedTab(id: "01J9ZQ3M6V8X0B2C4D5E6F7G8B", url: two, title: "Two")], selectedID: "01J9ZQ3M6V8X0B2C4D5E6F7G8A")
        let (module, engine, repository) = makeModule(services, repository: InMemoryBrowserTabRepository(saved))
        try await module.start()
        let model = try await shownModel(module)
        model.selectTab(id: "01J9ZQ3M6V8X0B2C4D5E6F7G8B")
        let pages = engine.pages
        #expect(pages.count == 2)
        pages[1].send(.stateChanged(BrowserPageState(url: two, title: "Two, just before the stop")))

        await module.stop()

        #expect(pages.allSatisfy { $0.calls.filter { $0 == .close }.count == 1 }, "Each page closes once, through the model")
        #expect(engine.pagesOpenAtShutDown == 0, "Every page was closed before the engine shut down")
        #expect(engine.shutDownCount == 1)
        #expect(repository.stored.tabs[1].title == "Two, just before the stop", "The last change was saved before the file closed")
        #expect(repository.isClosed)
        #expect(module.screen.current == nil)
        #expect(model.isClosed)
    }

    /// A lock builds the screen again: the same model, and so the same tabs and pages with their history, comes back.
    @Test(.timeLimit(.minutes(1))) func rebuildingTheScreenHandsTheSameModelAndPage() async throws {
        let services = try TestServices()
        let (module, engine, repository) = makeModule(services)
        try await module.start()
        let model = try await shownModel(module)
        _ = module.makeRootView(session: ModuleSession(id: "S1"))
        #expect(module.screen.current === model)
        await model.load()
        model.preparePage()
        #expect(engine.pages.count == 1)
        #expect(engine.pages[0].calls.isEmpty, "Nothing reloads on a rebuild")
        #expect(repository.loads == 1, "The tabs are read once per model")
        await module.stop()
    }

    /// A session closed in Recents and opened again is a new session: its old pages are closed and new ones made, and the
    /// new model reads the tabs the old one saved.
    @Test(.timeLimit(.minutes(1))) func aNewSessionClosesTheOldPagesAndKeepsTheTabs() async throws {
        let services = try TestServices()
        let (module, engine, _) = makeModule(services)
        try await module.start()
        let first = try await shownModel(module)
        first.openTab()
        let firstTabs = first.tabs.map(\.id)
        _ = module.makeRootView(session: ModuleSession(id: "S2"))
        let second = try #require(module.screen.current)
        #expect(second !== first)
        await second.load()
        #expect(await eventually { first.isClosed })
        #expect(engine.pages.allSatisfy { $0.isClosed })
        #expect(second.tabs.map(\.id) == firstTabs)
        second.preparePage()
        #expect(engine.pages.count == 3)
        await module.stop()
    }

    /// After `stop()` the engine refuses to make a page, so nothing reopens the store the cleanup is about to remove.
    @Test(.timeLimit(.minutes(1))) func noPageIsMadeAfterStop() async throws {
        let services = try TestServices()
        let (module, engine, _) = makeModule(services)
        try await module.start()
        await module.stop()
        let model = await loadedModel(engine: engine)
        model.preparePage()
        #expect(model.pageUnavailable)
        #expect(engine.pages.isEmpty)
    }

    // MARK: Background playback (ISA-90)

    /// Start sets the app's audio session up for playback (with the app's audio background mode, that is what lets a
    /// page's sound, and a video in picture in picture, carry on outside the app). Only once the tabs file opened: a start
    /// that fails sets nothing up, and `init` touches nothing.
    @Test(.timeLimit(.minutes(1))) func startSetsTheAudioSessionUpForPlayback() async throws {
        let services = try TestServices()
        let audio = AudioSessionSpy()
        let module = BrowserModule(context: services.context(), engine: FakeBrowserEngine(), repository: InMemoryBrowserTabRepository(), setUpPlaybackAudio: audio.setUp)
        #expect(audio.count == 0, "init touches nothing")
        try await module.start()
        #expect(audio.count == 1)
        await module.stop()
        #expect(audio.count == 1, "Stop leaves it: closing the pages already ended their media")

        let unreadable = InMemoryBrowserTabRepository()
        unreadable.failOpen()
        let failing = BrowserModule(context: services.context(), engine: FakeBrowserEngine(), repository: unreadable, setUpPlaybackAudio: audio.setUp)
        await #expect(throws: (any Error).self) { try await failing.start() }
        await failing.stop()
        #expect(audio.count == 1, "A failed start sets nothing up")
    }

    /// Background playback is a nicety: an audio session that can't be set up is logged, and the Browser still starts.
    @Test(.timeLimit(.minutes(1))) func anAudioSessionThatCantBeSetUpStillStartsTheBrowser() async throws {
        let services = try TestServices()
        let audio = AudioSessionSpy(failing: true)
        let module = BrowserModule(context: services.context(), engine: FakeBrowserEngine(), repository: InMemoryBrowserTabRepository(), setUpPlaybackAudio: audio.setUp)
        try await module.start()
        #expect(audio.count == 1)
        let model = try await shownModel(module)
        #expect(model.loadState == .ready)
        await module.stop()
    }

    /// A tab change saved while the device was locked fails (the app runs then when a page plays, ISA-90); coming back to
    /// the app writes it.
    @Test(.timeLimit(.minutes(1))) func aSaveThatFailedWhileLockedIsWrittenOnTheReturn() async throws {
        let services = try TestServices()
        let (module, _, repository) = makeModule(services)
        try await module.start()
        let model = try await shownModel(module)
        search(model, for: one)
        await module.appDidEnterBackground()
        let saved = repository.saves.count

        repository.failNextSave()
        model.openTab()
        // Waits for the failing write without retrying it, so the list is kept for the next flush.
        await model.flush()
        #expect(repository.saves.count == saved, "The locked save failed")

        await module.appWillEnterForeground()
        #expect(repository.saves.count == saved + 1)
        await module.stop()
    }

    /// Nothing the shell tells the module pauses the page on show: not the app leaving (Home, a lock) or coming back, and
    /// not a memory warning, which lets only hidden pages go.
    @Test(.timeLimit(.minutes(1))) func theBackgroundTheReturnAndAMemoryWarningLeaveTheShownPagePlaying() async throws {
        let services = try TestServices()
        let (module, engine, _) = makeModule(services)
        try await module.start()
        let model = try await shownModel(module)
        search(model, for: one)

        await module.appDidEnterBackground()
        await module.appWillEnterForeground()
        await module.didReceiveMemoryWarning()
        model.screenDisappeared()

        #expect(engine.pages.count == 1)
        #expect(engine.pages[0].calls == [.load(one)], "No pause, no stop, no close")
        await module.stop()
    }

    // MARK: Lifecycle hooks

    @Test(.timeLimit(.minutes(1))) func everyHookIsSafeInAnyOrderRepeatedAndBeforeAStart() async throws {
        let services = try TestServices()
        let (module, engine, repository) = makeModule(services)
        await module.didReceiveMemoryWarning()
        await module.appDidEnterBackground()
        await module.sessionDidClose("never-opened")
        await module.appWillEnterForeground()
        try await module.start()
        await module.sessionDidClose("never-opened")
        await module.appDidEnterBackground()
        await module.appDidEnterBackground()
        await module.didReceiveMemoryWarning()
        await module.didReceiveMemoryWarning()
        #expect(engine.pages.isEmpty)
        #expect(repository.saves.isEmpty)
        await module.stop()
        await module.appDidEnterBackground()
        await module.didReceiveMemoryWarning()
        await module.sessionDidClose("S1")
    }

    @Test(.timeLimit(.minutes(1))) func aSessionCloseForAnotherIDChangesNothing() async throws {
        let services = try TestServices()
        let (module, engine, _) = makeModule(services)
        try await module.start()
        let model = try await shownModel(module)

        await module.sessionDidClose("S-other")

        #expect(module.screen.current === model)
        #expect(!model.isClosed)
        #expect(engine.pages.allSatisfy { !$0.isClosed })
        await module.stop()
    }

    /// The trip to the background writes every change still waiting.
    @Test(.timeLimit(.minutes(1))) func goingToTheBackgroundSavesTheTabs() async throws {
        let services = try TestServices()
        let (module, engine, repository) = makeModule(services)
        try await module.start()
        let model = try await shownModel(module)
        let gate = Gate()
        repository.holdNextSave(until: gate)
        search(model, for: one)
        engine.pages[0].send(.stateChanged(BrowserPageState(url: one, title: "One")))
        let background = Task { await module.appDidEnterBackground() }
        #expect(await eventually { repository.savesStarted >= 1 })
        gate.open()
        await background.value

        #expect(repository.stored.tabs.map(\.title) == ["One"])
        #expect(repository.stored.selectedID == model.selectedTabID)
        await module.stop()
    }

    /// A stop cancels a background hook still waiting for its write; the stop's own save waits for that write before the
    /// file closes, so the change isn't lost.
    @Test(.timeLimit(.minutes(1))) func aBackgroundSaveCutShortByAStopStillLandsBeforeTheFileCloses() async throws {
        let services = try TestServices()
        let (module, engine, repository) = makeModule(services)
        try await module.start()
        let model = try await shownModel(module)
        await module.appDidEnterBackground()
        let gate = Gate()
        repository.holdNextSave(until: gate)
        search(model, for: two)
        engine.pages[0].send(.stateChanged(BrowserPageState(url: two, title: "Two")))
        let background = Task { await module.appDidEnterBackground() }
        #expect(await eventually { repository.savesStarted >= 2 })

        background.cancel()
        let stopping = Task { await module.stop() }
        gate.open()
        await stopping.value
        await background.value

        #expect(repository.stored.tabs.map(\.title) == ["Two"])
        #expect(repository.isClosed)
    }

    @Test(.timeLimit(.minutes(1))) func aMemoryWarningLetsHiddenPagesGo() async throws {
        let services = try TestServices()
        let (module, engine, _) = makeModule(services)
        try await module.start()
        let model = try await shownModel(module)
        model.openTab()

        await module.didReceiveMemoryWarning()

        #expect(engine.pages.count == 2)
        #expect(engine.pages[0].isClosed, "The hidden tab's page went")
        #expect(!engine.pages[1].isClosed, "The selected tab's stays")
        #expect(model.tabs.count == 2, "No tab is lost")
        await module.stop()
    }

    /// ISA-84's hook, adopted: a session closed from Recents through a real host lets every page go right then, after
    /// the tabs are saved; the tabs themselves stay saved, and the module keeps running.
    @Test(.timeLimit(.minutes(1))) func aSessionClosedFromRecentsReleasesEveryPageAndKeepsTheTabs() async throws {
        let repository = InMemoryBrowserTabRepository()
        let engine = FakeBrowserEngine()
        let entry = ModuleEntry(descriptor: BrowserModule.descriptor, cleanupExternalData: nil) {
            BrowserModule(context: $0, engine: engine, repository: repository)
        }
        let id = BrowserModule.descriptor.id
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: TemporaryWorkspace())
        #expect(await eventually { host.health(id) == .ready })
        let module = try #require(host.module(id) as? BrowserModule)
        await host.open(id)
        let session = try #require(host.session(for: id))
        let model = module.screen.model(for: session)
        await model.load()
        model.preparePage()
        model.openTab()
        search(model, for: one)
        engine.pages[1].send(.stateChanged(BrowserPageState(url: one, title: "One")))

        await host.closeSession(session.id)
        // A barrier: this hook runs after the close's in the module's lane.
        await host.deliver(.didReceiveMemoryWarning)

        #expect(model.isClosed, "willDrop finished before the barrier returned")
        #expect(engine.pages.count == 2)
        #expect(engine.pages.allSatisfy { $0.isClosed })
        #expect(engine.shutDownCount == 0, "Only the session's pages went; the module keeps running")
        #expect(repository.stored.tabs.count == 2)
        #expect(repository.stored.tabs[1].title == "One")
        #expect(module.screen.current == nil)
        #expect(host.health(id) == .ready)
        await host.stopAll()
    }

    /// The module's own model (no test shell) reaches the context's shell, so the Recents title works in the app.
    @Test(.timeLimit(.minutes(1))) func theScreenModelSetsTheModulesRecentsTitle() async throws {
        let services = try TestServices()
        let recorder = TitleRecorder()
        let module = BrowserModule(context: services.context(shell: recorder.shell), engine: FakeBrowserEngine(), repository: InMemoryBrowserTabRepository())
        try await module.start()
        _ = try await shownModel(module)
        #expect(recorder.titles == [BrowserTab.newTabTitle])
        await module.stop()
    }
}
