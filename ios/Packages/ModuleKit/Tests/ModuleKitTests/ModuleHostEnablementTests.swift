import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// Turning a module off and on from Settings, per account.
@MainActor struct ModuleHostEnablementTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), sleep: timer.sleep)
    }

    @Test func disablingStopsTheModuleRemovesItsTileAndSavesTheChoice() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log), .scripted(id: "dev.two", name: "Two", log: log)])
        let workspace = FakeWorkspace(enabled: ["dev.one", "dev.two"])
        await host.start(in: workspace)
        await eventually { host.tiles.allSatisfy { $0.health == .ready } }
        await host.open(ModuleID("dev.one"))

        try await host.setEnabled(false, for: ModuleID("dev.one"))

        #expect(host.tiles.map(\.descriptor.id.rawValue) == ["dev.two"])
        #expect(host.openModule == nil, "Its screen closes")
        #expect(!host.isEnabled(ModuleID("dev.one")))
        await eventually { log.stopped("dev.one") == 1 }
        #expect(workspace.enabledSaves == 1)
        #expect(log.stopped("dev.two") == 0)
    }

    @Test func enablingStartsAFreshInstanceInHomeOrder() async throws {
        let host = try host([.scripted(id: "dev.alpha", name: "Alpha", log: log), .scripted(id: "dev.beta", name: "Beta", log: log)])
        await host.start(in: FakeWorkspace(enabled: ["dev.beta"]))
        await eventually { host.health(ModuleID("dev.beta")) == .ready }
        #expect(log.made("dev.alpha") == 0, "Disabled modules are never built")

        try await host.setEnabled(true, for: ModuleID("dev.alpha"))

        #expect(host.tiles.map(\.descriptor.id.rawValue) == ["dev.alpha", "dev.beta"])
        await eventually { host.health(ModuleID("dev.alpha")) == .ready }
        #expect(log.made("dev.alpha") == 1)
    }

    @Test func turningAModuleOffAndOnAgainNeverOverlapsItsInstances() async throws {
        let stopHeld = Gate()
        let host = try host([.scripted(id: "dev.one", name: "One", log: log, stopGate: stopHeld)])
        let id = ModuleID("dev.one")
        await host.start(in: FakeWorkspace(enabled: ["dev.one"]))
        await eventually { host.health(id) == .ready }

        try await host.setEnabled(false, for: id)
        try await host.setEnabled(true, for: id)
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.one") == 1, "The old instance's stop() has not returned yet")
        #expect(host.health(id) == .starting)

        stopHeld.open()
        await eventually { host.health(id) == .ready }
        #expect(log.made("dev.one") == 2)
        #expect(log.violations.isEmpty)
    }

    @Test func aChoiceThatCannotBeSavedChangesNothing() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        workspace.setSavesFail(true)

        await #expect(throws: (any Error).self) { try await host.setEnabled(false, for: ModuleID("dev.one")) }

        #expect(host.health(ModuleID("dev.one")) == .ready)
        #expect(log.stopped("dev.one") == 0)
    }

    @Test func choicesForUnknownModulesOrWithNoWorkspaceAreRefused() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        await #expect(throws: ModuleHost.EnablementError.noWorkspace) { try await host.setEnabled(true, for: ModuleID("dev.one")) }

        await host.start(in: FakeWorkspace(enabled: []))
        await #expect(throws: ModuleHost.EnablementError.unknownModule) { try await host.setEnabled(true, for: ModuleID("dev.missing")) }
    }

    @Test func disablingAModuleWhileItStartsCancelsTheStartAndItNeverBecomesReady() async throws {
        let gate = Gate()
        let host = try host([.scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(gate) }])
        let id = ModuleID("dev.slow")
        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))
        await eventually { log.made("dev.slow") == 1 }

        try await host.setEnabled(false, for: id)

        await eventually { log.stopped("dev.slow") == 1 }
        #expect(host.health(id) == nil)
        #expect(host.tiles.isEmpty)
        gate.open()
        #expect(log.violations.isEmpty)
    }

    /// A stalled write must not hold stopAll behind it in the session chain.
    @Test func aStalledSaveIsBoundedAndChangesNothing() async throws {
        final class StalledSaves: ModuleWorkspace {
            let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
            let gate = Gate()
            func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { Set(descriptors.map(\.id)) }
            func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { FileManager.default.temporaryDirectory }
            func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { MemorySettingsStorage() }
            func setEnabled(_ enabled: Bool, for id: ModuleID) async throws { await gate.waitIgnoringCancellation() }
        }
        let workspace = StalledSaves()
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }

        let saving = Task { try await host.setEnabled(false, for: ModuleID("dev.one")) }
        // Two 10 s reads at load (enabled modules, then Recents), then the save's own limit.
        await eventually { timer.requested.filter { $0 == .seconds(10) }.count == 3 }
        timer.fire()
        await #expect(throws: ModuleHost.EnablementError.saveTimedOut) { try await saving.value }
        #expect(host.health(ModuleID("dev.one")) == .ready)
        workspace.gate.open()
    }

    @Test func enablingAnEnabledModuleSavesTheChoiceWithoutRestartingIt() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }

        try await host.setEnabled(true, for: ModuleID("dev.one"))

        #expect(log.made("dev.one") == 1)
        #expect(workspace.enabledSaves == 1, "The choice is still saved, so an explicit choice survives a later default change")
    }

    /// Found by the random interleavings (seed 9): enabling a module after a failed read, then reloading, started it twice.
    @Test func reloadAfterEnablingDuringAFailedReadKeepsTheRunningInstance() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        let workspace = FakeWorkspace(enabled: nil)
        await host.start(in: workspace)
        #expect(host.loadFailure != nil)

        try await host.setEnabled(true, for: ModuleID("dev.one"))
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        await host.reload()
        try await Task.sleep(for: .milliseconds(20))

        #expect(log.made("dev.one") == 1)
        #expect(host.health(ModuleID("dev.one")) == .ready)
        #expect(log.violations.isEmpty)
    }

    @Test func reloadStopsAModuleTheFreshReadNoLongerEnables() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log), .scripted(id: "dev.two", name: "Two", log: log)])
        let workspace = FakeWorkspace(enabled: nil)
        await host.start(in: workspace)
        try await host.setEnabled(true, for: ModuleID("dev.one"))
        await eventually { host.health(ModuleID("dev.one")) == .ready }

        workspace.setEnabled(["dev.two"])
        await host.reload()

        #expect(host.tiles.map(\.descriptor.id.rawValue) == ["dev.two"])
        await eventually { log.stopped("dev.one") == 1 }
        #expect(log.violations.isEmpty)
    }

    @Test func availableModulesListsTheWholeRegistryInHomeOrder() throws {
        let host = try host([.scripted(id: "dev.zeta", name: "Zeta", log: log), .scripted(id: "dev.alpha", name: "Alpha", log: log)])
        #expect(host.availableModules.map(\.displayName) == ["Alpha", "Zeta"])
    }
}
