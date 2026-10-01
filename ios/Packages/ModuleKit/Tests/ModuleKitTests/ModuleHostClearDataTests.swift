import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// Clear Data: the module is stopped first, only its data goes, and it comes back fresh.
@MainActor struct ModuleHostClearDataTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), sleep: timer.sleep)
    }

    @Test func clearsOnlyAfterTheModuleHasStoppedThenRestartsAFreshInstance() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one", "dev.two"])
        let host = try host([.scripted(id: "dev.one", name: "One", log: log), .scripted(id: "dev.two", name: "Two", log: log)])
        await host.start(in: workspace)
        await eventually { host.tiles.allSatisfy { $0.health == .ready } }
        await host.open(ModuleID("dev.one"))
        let liveAtClear = Mutex(-1)
        workspace.onClear { [log] in liveAtClear.withLock { $0 = log.live("dev.one") } }

        try await host.clearData(for: ModuleID("dev.one"))

        #expect(liveAtClear.withLock { $0 } == 0, "No instance was running while its data was removed")
        #expect(workspace.clearedIDs == ["dev.one"])
        #expect(host.openModule == nil)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        #expect(log.made("dev.one") == 2, "A fresh instance on empty data")
        #expect(log.made("dev.two") == 1, "Other modules are untouched")
        #expect(log.violations.isEmpty)
    }

    @Test func aModuleThatWontStopIsNotClearedAndKeepsRunningAfterwards() async throws {
        let stopHeld = Gate()
        let workspace = FakeWorkspace(enabled: ["dev.stuck"])
        let host = try host([.scripted(id: "dev.stuck", name: "Stuck", log: log, stopGate: stopHeld)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.stuck")) == .ready }

        let clearing = Task { try await host.clearData(for: ModuleID("dev.stuck")) }
        await eventually { timer.limitRequests == 2 }
        timer.fire()

        await #expect(throws: ModuleHost.ClearDataError.moduleWouldNotStop) { try await clearing.value }
        #expect(workspace.clearedIDs.isEmpty)
        stopHeld.open()
        await eventually { host.health(ModuleID("dev.stuck")) == .ready }
        #expect(log.violations.isEmpty)
    }

    @Test func aClearThatFailsRestartsTheModuleOnItsOldData() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        workspace.setClearFails(true)

        await #expect(throws: (any Error).self) { try await host.clearData(for: ModuleID("dev.one")) }

        await eventually { host.health(ModuleID("dev.one")) == .ready }
    }

    @Test func aDisabledModuleCanBeClearedAndStaysOff() async throws {
        let workspace = FakeWorkspace(enabled: [])
        let host = try host([.scripted(id: "dev.off", name: "Off", log: log)])
        await host.start(in: workspace)

        try await host.clearData(for: ModuleID("dev.off"))

        #expect(workspace.clearedIDs == ["dev.off"])
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.off") == 0)
    }

    @Test func theExternalCleanupHookGetsTheAccountAndItsFailureDoesNotUndoTheClear() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        let calls = Mutex<[AccountContext]>([])
        struct HookFailed: Error {}
        let scripted = ModuleEntry.scripted(id: "dev.one", name: "One", log: log)
        let entry = ModuleEntry(descriptor: scripted.descriptor, cleanupExternalData: { account in
            calls.withLock { $0.append(account) }
            throw HookFailed()
        }, make: scripted.make)
        let host = try host([entry])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }

        try await host.clearData(for: ModuleID("dev.one"))

        #expect(calls.withLock { $0 } == [workspace.account])
        #expect(workspace.clearedIDs == ["dev.one"])
    }

    @Test func clearingAnUnknownModuleOrWithNoWorkspaceIsRefused() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        await #expect(throws: ModuleHost.ClearDataError.noWorkspace) { try await host.clearData(for: ModuleID("dev.one")) }
        await host.start(in: FakeWorkspace(enabled: []))
        await #expect(throws: ModuleHost.ClearDataError.unknownModule) { try await host.clearData(for: ModuleID("dev.missing")) }
    }
}
