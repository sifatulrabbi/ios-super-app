import Foundation
import Observation
import Synchronization
import Testing
import ModuleKit
@testable import ModuleHost
@testable import FixtureModule

@MainActor struct FixtureModuleTests {
    private func context(router: CapabilityRouter = CapabilityRouter(), settings: MemorySettingsStorage = MemorySettingsStorage()) async throws -> ModuleContext {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return ModuleContext.forTests(id: FixtureModule.descriptor.id, root: root, settings: settings, router: router)
    }

    @Test func descriptorPassesRegistryChecks() throws {
        let registry = try ModuleRegistry([ModuleEntry(descriptor: FixtureModule.descriptor) { FixtureModule(context: $0) }])
        #expect(registry.descriptors == [FixtureModule.descriptor])
    }

    @Test func failOnceThrowsOnTheFirstStartOnly() async throws {
        let script = FixtureModule.StartScript(.failOnce)
        let context = try await context()
        await #expect(throws: (any Error).self) { try await FixtureModule(context: context, script: script).start() }
        try await FixtureModule(context: context, script: script).start()
    }

    @Test func hangEndsWhenCancelled() async throws {
        let module = FixtureModule(context: try await context(), script: .init(.hang))
        let task = Task { try await module.start() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func notifyPostsTheCountWithADestination() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let inbox = MemoryNotificationInbox()
        let context = ModuleContext.forTests(id: FixtureModule.descriptor.id, root: root, inbox: inbox)
        let model = FixtureViewModel(counter: FixtureCounter(file: root.appendingPathComponent("counter.json")), context: context)
        await model.increment()

        await model.notify()

        #expect(inbox.records.map(\.body) == ["The count is 1."])
        #expect(inbox.records.first?.destination == "count")
        #expect(model.problem == nil)
    }

    @Test func allowAlertsAsksOnceAndNotifyWithAlertSchedulesWhenAllowed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let system = FakeSystemNotifications(status: .notDetermined, answer: .granted)
        let context = ModuleContext.forTests(id: FixtureModule.descriptor.id, root: root, system: system)
        let model = FixtureViewModel(counter: FixtureCounter(file: root.appendingPathComponent("counter.json")), context: context)

        await model.allowAlerts()
        await model.notify(alert: true)

        #expect(model.alertsStatus == .granted)
        #expect(system.prompts == 1)
        #expect(system.scheduled.map(\.body) == ["The count is 0."])
    }

    @Test func counterSurvivesANewInstance() async throws {
        let file = try await context().storage.rootURL.appendingPathComponent("counter.json")
        #expect(try await FixtureCounter(file: file).load() == 0)
        #expect(try await FixtureCounter(file: file).add(3) == 3)
        #expect(try await FixtureCounter(file: file).load() == 3)
    }

    /// The actor runs one Add at a time, so concurrent Adds never read the same count and lose one.
    @Test(.timeLimit(.minutes(1))) func fiftyConcurrentAddsOnOneCounterAllCount() async throws {
        let counter = FixtureCounter(file: try await context().storage.rootURL.appendingPathComponent("counter.json"))

        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 1...50 { group.addTask { try await counter.add(1) } }
            try await group.waitForAll()
        }

        #expect(try await counter.load() == 50)
    }

    @Test(.timeLimit(.minutes(1))) func addAfterCloseThrowsAndLeavesTheFileAsItWas() async throws {
        let file = try await context().storage.rootURL.appendingPathComponent("counter.json")
        let counter = FixtureCounter(file: file)
        _ = try await counter.add(2)
        let saved = try Data(contentsOf: file)

        await counter.close()

        await #expect(throws: FixtureModule.FixtureError.counterClosed) { try await counter.add(1) }
        #expect(try Data(contentsOf: file) == saved)
    }

    /// No Add can write after `stop()`: a screen still open on a stopped module gets an error instead.
    @Test(.timeLimit(.minutes(1))) func stopClosesTheCounter() async throws {
        let module = FixtureModule(context: try await context())
        try await module.start()
        _ = try await module.counter.add(1)

        await module.stop()

        await #expect(throws: FixtureModule.FixtureError.counterClosed) { try await module.counter.add(1) }
        #expect(try await module.counter.load() == 1)
    }

    @Test func anUnreadableCounterFailsTheStartWithoutRewritingIt() async throws {
        let context = try await context()
        let file = context.storage.rootURL.appendingPathComponent("counter.json")
        try Data("not json".utf8).write(to: file)

        await #expect(throws: (any Error).self) { try await FixtureModule(context: context).start() }
        #expect(try Data(contentsOf: file) == Data("not json".utf8))
    }

    @Test func startRegistersTheEchoCapability() async throws {
        let router = CapabilityRouter()
        try await FixtureModule(context: try await context(router: router)).start()

        let caller = RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("dev.other")))
        #expect(try await caller.perform(FixtureEcho.self, input: "hi") == "Fixture heard: hi")
    }

    /// ISA-58: a real host delivers each event to the running fixture, which counts it for its screen.
    @Test(.timeLimit(.minutes(1))) func aRealHostDeliversEachLifecycleEventToTheFixturesCounts() async throws {
        let (host, fixture) = try await runningFixture()

        await host.deliver(.didEnterBackground)
        await host.deliver(.willEnterForeground)
        await host.deliver(.didReceiveMemoryWarning)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(fixture.lifecycle.backgrounds == 1)
        #expect(fixture.lifecycle.foregrounds == 1)
        #expect(fixture.lifecycle.memoryWarnings == 2)
        await host.stopAll()
    }

    /// A real host running the fixture, and the instance it made.
    private func runningFixture() async throws -> (ModuleHost, FixtureModule) {
        let made = Mutex<FixtureModule?>(nil)
        let host = ModuleHost(registry: try ModuleRegistry([ModuleEntry(descriptor: FixtureModule.descriptor) { context in
            let module = FixtureModule(context: context)
            made.withLock { $0 = module }
            return module
        }]))
        await host.start(in: FakeWorkspace(enabled: ["dev.fixture"]))
        await whenObserved { host.health(FixtureModule.descriptor.id) == .ready }
        return (host, try #require(made.withLock { $0 }))
    }

    /// ISA-67: a lock takes the shell off screen, and the fixture's screen is built again on unlock. Its model lives in the
    /// instance, so building it again, or closing and reopening it from Home, hands the view the same model with what was
    /// typed. Closing the session starts over, and a stop lets the model go.
    @Test(.timeLimit(.minutes(1))) func theScreenModelOutlivesItsViewsUntilTheSessionClosesOrTheModuleStops() async throws {
        let (host, fixture) = try await runningFixture()
        let id = FixtureModule.descriptor.id
        await host.open(id)
        let session = try #require(host.session(for: id))
        _ = fixture.makeRootView(session: session)
        let model = try #require(fixture.screen.current)
        model.note = "Draft before the lock"

        // What a lock does: the shell asks for the screen again.
        _ = fixture.makeRootView(session: session)
        host.closeScreen()
        await host.open(id)
        _ = fixture.makeRootView(session: try #require(host.session(for: id)))

        #expect(fixture.screen.current === model)
        #expect(model.note == "Draft before the lock")

        await host.closeSession(session.id)
        await host.open(id)
        let next = try #require(host.session(for: id))
        #expect(next.id != session.id)
        _ = fixture.makeRootView(session: next)
        #expect(fixture.screen.current !== model)
        #expect(fixture.screen.current?.note == "")

        await host.stopAll()
        #expect(fixture.screen.current == nil)
    }

    /// ISA-67: the model outlives the screen, so it reads full screen from the shell instead of keeping a copy. Before,
    /// the shell's handle left full screen while the screen still offered "Leave full screen", and after a lock the
    /// screen offered "Full screen" while the shell stayed in it.
    @Test(.timeLimit(.minutes(1))) func theFullScreenButtonFollowsTheShellWhenTheShellLeavesFullScreenOnItsOwn() async throws {
        let (host, fixture) = try await runningFixture()
        let id = FixtureModule.descriptor.id
        await host.open(id)
        let model = fixture.screen.model(for: try #require(host.session(for: id)))
        #expect(!model.fullScreen)

        model.toggleFullScreen()
        #expect(host.isFullScreen)
        #expect(model.fullScreen)

        host.exitFullScreen()
        #expect(!model.fullScreen, "The shell's handle")

        model.toggleFullScreen()
        model.returnHome()
        #expect(!host.isFullScreen)
        #expect(!model.fullScreen, "The screen closed")
        await host.stopAll()
    }

    /// The promise `ShellInteraction.isFullScreen` makes: read in a SwiftUI body, a change updates the view. SwiftUI tracks
    /// a body with `withObservationTracking`, so a read of `model.fullScreen` there must be told when the shell's handle
    /// leaves full screen.
    @Test(.timeLimit(.minutes(1))) func readingFullScreenIsObservedSoTheShellsHandleUpdatesTheScreen() async throws {
        let (host, fixture) = try await runningFixture()
        let id = FixtureModule.descriptor.id
        await host.open(id)
        let model = fixture.screen.model(for: try #require(host.session(for: id)))
        model.toggleFullScreen()
        let changed = Mutex(false)

        let read = withObservationTracking { model.fullScreen } onChange: { changed.withLock { $0 = true } }
        host.exitFullScreen()

        #expect(read)
        #expect(changed.withLock { $0 })
        #expect(!model.fullScreen)
        await host.stopAll()
    }

    @Test func settingsSavedInAnotherFormatFailTheStart() async throws {
        let settings = MemorySettingsStorage(StoredModuleSettings(schemaVersion: 9, payload: Data("{}".utf8)))
        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: 9, expected: 1)) {
            try await FixtureModule(context: try await context(settings: settings)).start()
        }
    }
}
