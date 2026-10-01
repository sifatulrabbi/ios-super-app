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

    /// Found by the Clear Data UI test: Settings read `health` straight from the lane, which isn't observable, so after a
    /// clear it never saw the module come back to ready.
    @Test func aViewReadingHealthAndModuleIsToldWhenTheModuleComesBack() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        let restartHeld = Gate()
        let starts = Mutex(0)
        let host = try host([.scripted(id: "dev.one", name: "One", log: log) {
            starts.withLock { $0 += 1; return $0 } == 1 ? .succeed : .waitFor(restartHeld)
        }])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        try await host.clearData(for: ModuleID("dev.one"))
        await eventually { log.made("dev.one") == 2 }
        #expect(host.health(ModuleID("dev.one")) == .starting)
        #expect(host.module(ModuleID("dev.one")) == nil)

        let changed = Mutex(false)
        withObservationTracking {
            _ = host.health(ModuleID("dev.one"))
            _ = host.module(ModuleID("dev.one"))
        } onChange: { changed.withLock { $0 = true } }
        restartHeld.open()
        await eventually { host.health(ModuleID("dev.one")) == .ready }

        #expect(changed.withLock { $0 }, "An observer of health is told the module is ready again")
        #expect(host.module(ModuleID("dev.one")) != nil)
    }

    /// Found while hardening Clear Data: Retry isn't in the session chain, so after the stop it could start a failed module
    /// on data that was being deleted. The clear now runs in the module's lane, which Retry also has to queue behind.
    @Test func retryDuringAClearWaitsUntilTheClearHasFinished() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.flaky"])
        let starts = Mutex(0)
        let host = try host([.scripted(id: "dev.flaky", name: "Flaky", log: log) {
            starts.withLock { $0 += 1; return $0 } == 1 ? .fail : .succeed
        }])
        await host.start(in: workspace)
        await eventually { if case .failed = host.health(ModuleID("dev.flaky")) { true } else { false } }
        let clearHeld = Gate()
        let inClear = Mutex(false)
        workspace.onClear { inClear.withLock { $0 = true } }
        workspace.holdClears(until: clearHeld)

        let clearing = Task { try await host.clearData(for: ModuleID("dev.flaky")) }
        await eventually { inClear.withLock { $0 } }
        host.retry(ModuleID("dev.flaky"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(log.made("dev.flaky") == 1, "No instance is made while the clear is running")

        clearHeld.open()
        try await clearing.value
        await eventually { host.health(ModuleID("dev.flaky")) == .ready }
        #expect(log.made("dev.flaky") == 2)
        #expect(log.violations.isEmpty)
    }

    /// Found in the ISA-23 data-safety review: a time limit on the clear itself let the module restart while the clear was
    /// still deleting, so the late delete could remove what the fresh instance wrote. Only the report back is limited now.
    @Test func aSlowClearIsReportedButTheModuleOnlyRestartsOnceItHasFinished() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        let clearHeld = Gate()
        let inClear = Mutex(false)
        workspace.onClear { inClear.withLock { $0 = true } }
        workspace.holdClears(until: clearHeld)

        let requestsBefore = timer.limitRequests
        let clearing = Task { try await host.clearData(for: ModuleID("dev.one")) }
        // One limit for the stop, then one for the clear itself.
        await eventually { inClear.withLock { $0 } && timer.limitRequests == requestsBefore + 2 }
        timer.fire()
        await #expect(throws: ModuleHost.ClearDataError.stillClearing) { try await clearing.value }
        try await Task.sleep(for: .milliseconds(30))
        #expect(log.made("dev.one") == 1, "No restart while the clear is still running")

        clearHeld.open()
        await eventually { log.made("dev.one") == 2 && host.health(ModuleID("dev.one")) == .ready }
        #expect(workspace.clearedIDs == ["dev.one"])
        #expect(log.violations.isEmpty)
    }

    /// Found in the ISA-23 data-safety review: locking waited behind a slow clear for up to a minute.
    @Test func stopAllDoesNotWaitForAClearAndNothingRestartsAfterIt() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        let clearHeld = Gate()
        let inClear = Mutex(false)
        workspace.onClear { inClear.withLock { $0 = true } }
        workspace.holdClears(until: clearHeld)

        let clearing = Task { try await host.clearData(for: ModuleID("dev.one")) }
        await eventually { inClear.withLock { $0 } }
        let stopping = Task { await host.stopAll() }
        await #expect(throws: ModuleHost.ClearDataError.stillClearing) { try await clearing.value }

        clearHeld.open()
        await stopping.value
        try await Task.sleep(for: .milliseconds(30))
        #expect(workspace.clearedIDs == ["dev.one"], "A clear that had begun still finishes")
        #expect(log.made("dev.one") == 1, "Nothing restarts after stopAll")
        #expect(log.live("dev.one") == 0)
    }

    /// Found in the ISA-23 delta review: locking before the module had stopped gave no message, though nothing was cleared.
    @Test func lockingBeforeTheModuleStoppedReportsThatNothingWasRemoved() async throws {
        let stopHeld = Gate()
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        let host = try host([.scripted(id: "dev.one", name: "One", log: log, stopGate: stopHeld)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        let requestsBefore = timer.limitRequests

        let clearing = Task { try await host.clearData(for: ModuleID("dev.one")) }
        await eventually { timer.limitRequests == requestsBefore + 1 }
        let stopping = Task { await host.stopAll() }
        await #expect(throws: ModuleHost.ClearDataError.interrupted) { try await clearing.value }

        stopHeld.open()
        await stopping.value
        try await Task.sleep(for: .milliseconds(30))
        #expect(workspace.clearedIDs.isEmpty, "The clear never runs once it was given up")
        #expect(log.live("dev.one") == 0)
    }

    @Test func clearingAnUnknownModuleOrWithNoWorkspaceIsRefused() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        await #expect(throws: ModuleHost.ClearDataError.noWorkspace) { try await host.clearData(for: ModuleID("dev.one")) }
        await host.start(in: FakeWorkspace(enabled: []))
        await #expect(throws: ModuleHost.ClearDataError.unknownModule) { try await host.clearData(for: ModuleID("dev.missing")) }
    }
}
