import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import BrowserModule

/// What every module proves before it is registered, with a fake engine so no WebKit view is made.
@MainActor struct BrowserModuleTests {
    private let entry = ModuleEntry(descriptor: BrowserModule.descriptor, cleanupExternalData: BrowserModule.cleanupExternalData) { BrowserModule(context: $0) }

    private func makeModule(_ services: TestServices, workspaceID: String = BrowserStoreIDTests.workspaceA) -> (BrowserModule, FakeBrowserEngine) {
        let engine = FakeBrowserEngine()
        return (BrowserModule(context: services.context(workspaceID: workspaceID), engine: engine), engine)
    }

    @Test func descriptorPassesTheRegistry() throws {
        let registry = try ModuleRegistry([entry])
        #expect(registry.descriptors == [BrowserModule.descriptor])
        #expect(BrowserModule.descriptor.id == ModuleID("core.browser"))
        #expect(BrowserModule.descriptor.storageSchemaVersion == 1)
        #expect(BrowserModule.descriptor.enabledByDefault)
    }

    /// The real module, with its real (WebKit) engine: starting opens no store, so this runs without WebKit doing anything.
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

    @Test(.timeLimit(.minutes(1))) func startWritesNothingRegistersNothingAndPromptsForNothing() async throws {
        let services = try TestServices()
        let (module, engine) = makeModule(services)
        try await module.start()
        #expect(try FileManager.default.contentsOfDirectory(atPath: services.root.path).isEmpty)
        #expect(services.capabilities.registered.isEmpty)
        #expect(services.permissions.promptCount == 0)
        #expect(services.notifications.posted == 0)
        #expect(engine.pages.isEmpty, "No page (and so no store) until the screen needs one")
        await module.stop()
    }

    /// The host calls `stop()` after a start that threw, timed out, or was cancelled, and it must be safe to repeat.
    @Test(.timeLimit(.minutes(1))) func stopIsSafeWithoutAStartAfterAFailedStartAndWhenRepeated() async throws {
        let services = try TestServices()
        let (module, engine) = makeModule(services)
        await module.stop()
        await module.stop()
        #expect(engine.shutDownCount == 2)

        let failed = BrowserModule(context: services.context(workspaceID: "nope"))
        await #expect(throws: BrowserStoreIDError.invalidWorkspaceID) { try await failed.start() }
        await failed.stop()
        await failed.stop()
    }

    @Test(.timeLimit(.minutes(1))) func stopClosesTheOpenPageAndShutsDownTheEngine() async throws {
        let services = try TestServices()
        let (module, engine) = makeModule(services)
        try await module.start()
        _ = module.makeRootView(session: ModuleSession(id: "S1"))
        let model = try #require(module.screen.current)
        model.preparePage()
        let page = try #require(engine.pages.first)

        await module.stop()

        #expect(page.calls == [.close], "The page closes once, through the model, before the engine shuts down")
        #expect(engine.shutDownCount == 1)
        #expect(module.screen.current == nil)
        #expect(model.isClosed)
    }

    /// A lock builds the screen again: the same model, and so the same page with its history, comes back.
    @Test(.timeLimit(.minutes(1))) func rebuildingTheScreenHandsTheSameModelAndPage() async throws {
        let services = try TestServices()
        let (module, engine) = makeModule(services)
        try await module.start()
        _ = module.makeRootView(session: ModuleSession(id: "S1"))
        let model = try #require(module.screen.current)
        model.preparePage()
        _ = module.makeRootView(session: ModuleSession(id: "S1"))
        #expect(module.screen.current === model)
        model.preparePage()
        #expect(engine.pages.count == 1)
        #expect(engine.pages[0].calls.isEmpty, "Nothing reloads on a rebuild")
        await module.stop()
    }

    /// A session closed in Recents and opened again is a new session: its old page is closed, a new one made.
    @Test(.timeLimit(.minutes(1))) func aNewSessionClosesTheOldPage() async throws {
        let services = try TestServices()
        let (module, engine) = makeModule(services)
        try await module.start()
        _ = module.makeRootView(session: ModuleSession(id: "S1"))
        let first = try #require(module.screen.current)
        first.preparePage()
        _ = module.makeRootView(session: ModuleSession(id: "S2"))
        let second = try #require(module.screen.current)
        #expect(second !== first)
        #expect(await eventually { first.isClosed })
        #expect(engine.pages[0].calls == [.close])
        second.preparePage()
        #expect(engine.pages.count == 2)
        await module.stop()
    }

    /// After `stop()` the engine refuses to make a page, so nothing reopens the store the cleanup is about to remove.
    @Test(.timeLimit(.minutes(1))) func noPageIsMadeAfterStop() async throws {
        let services = try TestServices()
        let (module, engine) = makeModule(services)
        try await module.start()
        await module.stop()
        let model = BrowserScreenModel(engine: engine)
        model.preparePage()
        #expect(model.pageUnavailable)
        #expect(engine.pages.isEmpty)
    }
}
