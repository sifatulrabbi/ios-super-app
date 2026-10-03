import Foundation
import Synchronization
import SwiftUI
import Testing
import ModuleKit
@testable import ModuleHost

/// The services the host hands a module, and how each one ends with the module's run.
@MainActor struct ModuleHostServicesTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), sleep: timer.sleep)
    }

    /// Calls `Echo` the way another module would, through a module's own context.
    private func echo(through context: ModuleContext?) async throws -> String {
        try await #require(context).capabilities.perform(Echo.self, input: "hi")
    }

    @Test func aReadyModulesCapabilityIsReachableThroughTheBus() async throws {
        let host = try host([.scripted(id: "dev.provider", name: "Provider", log: log) { .registerEcho }])
        await host.start(in: FakeWorkspace(enabled: ["dev.provider"]))
        await eventually { host.health(ModuleID("dev.provider")) == .ready }

        #expect(try await echo(through: log.context("dev.provider")) == "dev.provider: hi")
    }

    @Test func aFailedStartLosesItsCapabilitiesAndRetryRegistersThemAgain() async throws {
        let attempts = Mutex(0)
        let host = try host([.scripted(id: "dev.provider", name: "Provider", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .registerEchoThenFail : .registerEcho
        }])
        let id = ModuleID("dev.provider")
        await host.start(in: FakeWorkspace(enabled: ["dev.provider"]))
        await eventually { host.health(id) == .failed(ModuleFailure(.startupFailed)) }
        await #expect(throws: CapabilityError.unavailable(Echo.id)) { try await echo(through: log.context("dev.provider")) }

        host.retry(id)
        await eventually { host.health(id) == .ready }
        #expect(try await echo(through: log.context("dev.provider")) == "dev.provider: hi")
    }

    @Test func aTimedOutStartLosesItsCapabilitiesBeforeItsWorkExits() async throws {
        let gate = Gate()
        let host = try host([.scripted(id: "dev.slow", name: "Slow", log: log) { .registerEchoThenWaitFor(gate) }])
        let id = ModuleID("dev.slow")
        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))
        await eventually { timer.limitRequests == 1 }
        await eventually { log.context("dev.slow") != nil }
        // Registered while still starting.
        let registered = Mutex(false)
        for _ in 0..<2_000 where !registered.withLock({ $0 }) {
            if (try? await echo(through: log.context("dev.slow"))) == "dev.slow: hi" { registered.withLock { $0 = true } } else { try await Task.sleep(for: .milliseconds(1)) }
        }
        #expect(registered.withLock { $0 })

        timer.fire()
        await eventually { host.health(id) == .failed(ModuleFailure(.startupTimeout)) }
        await #expect(throws: CapabilityError.unavailable(Echo.id)) { try await echo(through: log.context("dev.slow")) }
    }

    @Test func twoProvidersOfOneCapabilityLeaveOneReadyAndOneWithACapabilityConflict() async throws {
        let host = try host([
            .scripted(id: "dev.alpha", name: "Alpha", log: log) { .registerEcho },
            .scripted(id: "dev.beta", name: "Beta", log: log) { .registerEcho },
        ])
        await host.start(in: FakeWorkspace(enabled: ["dev.alpha", "dev.beta"]))
        await eventually { host.tiles.count == 2 && host.tiles.allSatisfy { if case .ready = $0.health { true } else if case .failed = $0.health { true } else { false } } }

        #expect(Set(host.tiles.map(\.health)) == [.ready, .failed(ModuleFailure(.capabilityConflict))])
    }

    @Test func stopAllRemovesEveryCapabilityAndAStoppedRunCannotRegister() async throws {
        let host = try host([.scripted(id: "dev.provider", name: "Provider", log: log) { .registerEcho }])
        await host.start(in: FakeWorkspace(enabled: ["dev.provider"]))
        await eventually { host.health(ModuleID("dev.provider")) == .ready }
        let context = log.context("dev.provider")

        await host.stopAll()

        await #expect(throws: CapabilityError.unavailable(Echo.id)) { try await echo(through: context) }
        await #expect(throws: CapabilityError.registrationClosed) { try await context?.capabilities.register(Echo.self) { $0 } }
    }

    /// The run closes before stop() is called, so its capabilities are already gone while a slow stop() runs.
    @Test(.timeLimit(.minutes(1))) func capabilitiesAreGoneBeforeStopIsCalled() async throws {
        let stopHeld = Gate()
        let host = try host([.scripted(id: "dev.provider", name: "Provider", log: log, stopGate: stopHeld) { .registerEcho }])
        await host.start(in: FakeWorkspace(enabled: ["dev.provider"]))
        await eventually { host.health(ModuleID("dev.provider")) == .ready }
        let context = log.context("dev.provider")

        let stopping = Task { await host.stopAll() }
        // Wait for stop() to begin, not for a fixed time: a busy main actor could leave the stop unstarted and Echo
        // still registered. The lane closes the run before it calls stop(), so from here Echo must be gone.
        await eventually { log.stopsRunning("dev.provider") == 1 }
        #expect(log.stopped("dev.provider") == 0, "stop() is still held")
        await #expect(throws: CapabilityError.unavailable(Echo.id)) { try await echo(through: context) }

        stopHeld.open()
        timer.fire()
        await stopping.value
    }

    @Test func aBadgeIsClearedWhenItsRunEnds() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        try #require(log.context("dev.one")).shell.setBadge(3)
        #expect(host.tiles.first?.badge == 3)

        await host.stopAll()
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        #expect(host.tiles.first?.badge == nil)
    }

    @Test func aModuleSetsItsBadgeAndZeroClearsIt() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        await host.start(in: FakeWorkspace(enabled: ["dev.one"]))
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        let shell = try #require(log.context("dev.one")).shell

        shell.setBadge(4)
        #expect(host.tiles.first?.badge == 4)
        shell.setBadge(0)
        #expect(host.tiles.first?.badge == nil)
    }

    @Test func aClosedRunCannotTouchTheBadgeOrNavigation() async throws {
        let attempts = Mutex(0)
        let host = try host([.scripted(id: "dev.flaky", name: "Flaky", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .fail : .succeed
        }])
        let id = ModuleID("dev.flaky")
        await host.start(in: FakeWorkspace(enabled: ["dev.flaky"]))
        await eventually { host.health(id) == .failed(ModuleFailure(.startupFailed)) }
        let oldShell = try #require(log.context("dev.flaky")).shell

        host.retry(id)
        await eventually { host.health(id) == .ready }
        await host.open(id)
        oldShell.setBadge(9)
        oldShell.returnHome()

        #expect(host.tiles.first?.badge == nil)
        #expect(host.openModule == id)
        log.context("dev.flaky")?.shell.returnHome()
        #expect(host.openModule == nil)
    }

    @Test func openIsIgnoredUntilReadyAndClearsWhenTheModuleStops() async throws {
        let gate = Gate()
        let host = try host([.scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(gate) }])
        let id = ModuleID("dev.slow")
        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))

        await host.open(id)
        #expect(host.openModule == nil)
        gate.open()
        await eventually { host.health(id) == .ready }
        await host.open(id)
        #expect(host.openModule == id)

        await host.stopAll()
        #expect(host.openModule == nil)
    }

    @Test func eachModuleGetsItsOwnSettingsFromTheWorkspace() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log), .scripted(id: "dev.two", name: "Two", log: log)])
        await host.start(in: FakeWorkspace(enabled: ["dev.one", "dev.two"]))
        await eventually { host.tiles.allSatisfy { $0.health == .ready } }

        try await #require(log.context("dev.one")).settings.set(.init(step: 10), for: StepSettings.self)

        #expect(try await #require(log.context("dev.one")).settings.value(StepSettings.self) == .init(step: 10))
        #expect(try await #require(log.context("dev.two")).settings.value(StepSettings.self) == StepSettings.defaultValue)
    }

    @Test func settingsSavedInAnotherFormatFailTheStartWithSettingsUnavailable() async throws {
        final class OldSettingsWorkspace: ModuleWorkspace {
            let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
            func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { Set(descriptors.map(\.id)) }
            func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { FileManager.default.temporaryDirectory }
            func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage {
                MemorySettingsStorage(StoredModuleSettings(schemaVersion: 7, payload: Data("{}".utf8)))
            }
        }
        final class ReadsSettings: ShellModule {
            let context: ModuleContext
            init(context: ModuleContext) { self.context = context }
            func start() async throws { _ = try await context.settings.value(StepSettings.self) }
            func stop() async {}
            @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(EmptyView()) }
        }
        let descriptor = ModuleDescriptor(id: ModuleID("dev.reader"), displayName: "Reader", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
        let host = try host([ModuleEntry(descriptor: descriptor) { ReadsSettings(context: $0) }])
        await host.start(in: OldSettingsWorkspace())

        await eventually { host.health(ModuleID("dev.reader")) == .failed(ModuleFailure(.settingsUnavailable)) }
    }

    @Test func aFailedSettingsMigrationFailsTheStartWithItsOwnCodeAndKeepsTheRow() async throws {
        let v1 = StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":4}"#.utf8))
        let storage = MemorySettingsStorage(v1)
        let host = try host([SettingsReader<BrokenMigrationSettings>.entry])
        await host.start(in: OneSettingsRowWorkspace(storage: storage))

        await eventually { host.health(ModuleID("dev.reader")) == .failed(ModuleFailure(.settingsMigrationFailed)) }
        guard case .failed(let failure) = host.health(ModuleID("dev.reader")) else { Issue.record("not failed"); return }
        #expect(failure.code == .settingsMigrationFailed)
        #expect(failure.message.contains("migrationFailed(from: 1, to: 2)"))
        #expect(storage.current == v1)
    }

    @Test func aModuleStartsOnMigratedSettingsAndTheRowIsUpgraded() async throws {
        let storage = MemorySettingsStorage(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":4}"#.utf8)))
        let host = try host([SettingsReader<StrideSettings>.entry])
        await host.start(in: OneSettingsRowWorkspace(storage: storage))

        await eventually { host.health(ModuleID("dev.reader")) == .ready }
        #expect(storage.current?.schemaVersion == 3)
    }

    @Test func notificationsPostIntoTheWorkspaceInboxAndAHostWithoutIOSDeliveryNeverPrompts() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        let context = try #require(log.context("dev.one"))

        try await context.notifications.post(.init(title: "t", body: "b"))
        #expect(workspace.inbox.records.map(\.moduleID) == [ModuleID("dev.one")])
        await #expect(throws: ShellServiceError.notAvailableYet) { try await context.permissions.request(.notifications) }
    }
}

/// A workspace whose every module shares one in-memory settings row the test can inspect.
private final class OneSettingsRowWorkspace: ModuleWorkspace {
    let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    let storage: MemorySettingsStorage
    init(storage: MemorySettingsStorage) { self.storage = storage }
    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { Set(descriptors.map(\.id)) }
    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { FileManager.default.temporaryDirectory }
    func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { storage }
}

/// `dev.reader`, a module whose start reads settings of type `D`, so settings errors surface as start failures.
private final class SettingsReader<D: ModuleSettingsDefinition>: ShellModule {
    static var entry: ModuleEntry {
        let descriptor = ModuleDescriptor(id: ModuleID("dev.reader"), displayName: "Reader", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
        return ModuleEntry(descriptor: descriptor) { SettingsReader(context: $0) }
    }
    let context: ModuleContext
    init(context: ModuleContext) { self.context = context }
    func start() async throws { _ = try await context.settings.value(D.self) }
    func stop() async {}
    @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(EmptyView()) }
}
