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
        host.open(ModuleID("dev.one"))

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

    @Test func settingTheSameChoiceTwiceDoesNothingTheSecondTime() async throws {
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
