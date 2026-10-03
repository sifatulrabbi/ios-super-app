import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// Paths that could leave two instances of one module running at once. Each came from a PR #13 review;
/// the `ModuleLog` ledger records any breach, so every test also asserts it stayed empty.
@MainActor struct ModuleHostOverlapTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    /// Enabled-list reads wait for a gate, or fail the first time, so a test can land a second call during the read.
    final class ScriptedListWorkspace: ModuleWorkspace {
        let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        private let gate: Gate?
        private let failFirst: Bool
        private let reads = Mutex(0)

        init(gate: Gate? = nil, failFirst: Bool = false) {
            self.gate = gate
            self.failFirst = failFirst
        }

        /// Enabled-list reads that have begun.
        var readCount: Int { reads.withLock { $0 } }

        func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> {
            let read = reads.withLock { $0 += 1; return $0 }
            if failFirst, read == 1 { throw ScriptError() }
            if let gate { try await gate.wait() } else { try await Task.sleep(for: .milliseconds(30)) }
            return Set(descriptors.map(\.id))
        }

        func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { FileManager.default.temporaryDirectory }
        func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { MemorySettingsStorage() }
    }

    /// Starts a module that ignores cancellation, then stops everything and lets stopAll give up waiting for it.
    private func abandonStuckStart(_ host: ModuleHost, in workspace: any ModuleWorkspace) async {
        await host.start(in: workspace)
        await eventually { timer.limitRequests == 1 }
        let stopping = Task { await host.stopAll() }
        await eventually { timer.limitRequests == 2 }
        timer.fire()
        await stopping.value
    }

    @Test func aRestartWaitsForAnAbandonedStartAndThenStartsOnce() async throws {
        let stuck = Gate()
        let attempts = Mutex(0)
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.stuck", name: "Stuck", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .ignoreCancellationUntil(stuck) : .succeed
        }]), sleep: timer.sleep)
        let id = ModuleID("dev.stuck")
        let workspace = FakeWorkspace(enabled: ["dev.stuck"])
        await abandonStuckStart(host, in: workspace)

        await host.start(in: workspace)
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.stuck") == 1, "The restart must not build a second instance while the first start is still running")
        #expect(host.health(id) == .starting)

        stuck.open()
        await eventually { host.health(id) == .ready }
        #expect(log.made("dev.stuck") == 2)
        #expect(log.live("dev.stuck") == 1)
        host.retry(id)
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.live("dev.stuck") == 1)
        #expect(log.violations.isEmpty)
    }

    /// A restart queued behind a start that never exits shows Starting… and builds nothing, however long it waits.
    @Test func aRestartStaysStartingWhileTheOldStartNeverExits() async throws {
        let stuck = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.stuck", name: "Stuck", log: log) { .ignoreCancellationUntil(stuck) }]), sleep: timer.sleep)
        let id = ModuleID("dev.stuck")
        let workspace = FakeWorkspace(enabled: ["dev.stuck"])
        await abandonStuckStart(host, in: workspace)

        await host.start(in: workspace)
        timer.fire()
        try await Task.sleep(for: .milliseconds(20))
        #expect(host.health(id) == .starting)
        #expect(log.made("dev.stuck") == 1)

        stuck.open()
        await eventually { log.made("dev.stuck") == 2 }
        #expect(log.violations.isEmpty)
        stuck.open()
    }

    /// Found in the second review of PR #13: a ready module was stopped only after stopAll's wait, so a start during that wait built a second copy.
    @Test func aStartDuringASlowStopWaitsForStopToReturn() async throws {
        let stopHeld = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.ready", name: "Ready", log: log, stopGate: stopHeld)]), sleep: timer.sleep)
        let id = ModuleID("dev.ready")
        let workspace = FakeWorkspace(enabled: ["dev.ready"])
        await host.start(in: workspace)
        await eventually { host.health(id) == .ready }

        // Timer 1 was the module's own startup limit; timer 2 is stopAll's bounded wait.
        let stopping = Task { await host.stopAll() }
        await eventually { timer.limitRequests == 2 }
        timer.fire()
        await stopping.value
        await host.start(in: workspace)
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.ready") == 1, "stop() has not returned, so no second instance yet")
        #expect(host.health(id) == .starting)

        stopHeld.open()
        await eventually { host.health(id) == .ready }
        #expect(log.made("dev.ready") == 2)
        #expect(log.violations.isEmpty)
    }

    @Test func aSecondStopAllIsBoundedAndCancelsTheQueuedRestart() async throws {
        let stuck = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.stuck", name: "Stuck", log: log) { .ignoreCancellationUntil(stuck) }]), sleep: timer.sleep)
        let workspace = FakeWorkspace(enabled: ["dev.stuck"])
        await abandonStuckStart(host, in: workspace)
        await host.start(in: workspace)

        let secondStop = Task { await host.stopAll() }
        await eventually { timer.limitRequests == 3 }
        timer.fire()
        await secondStop.value
        #expect(host.tiles.isEmpty)

        stuck.open()
        await eventually { log.stopped("dev.stuck") == 1 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.stuck") == 1, "The restart was stopped before it ran, so it never builds")
        #expect(log.violations.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func stopAllDuringTheEnabledListReadStartsNothingFromThatRead() async throws {
        let gate = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.one", name: "One", log: log)]), sleep: timer.sleep)
        let workspace = ScriptedListWorkspace(gate: gate)

        // Wait for each read to begin rather than for a fixed time, so stopAll really lands during the first read and the
        // second start is really reading when the gate opens.
        let first = Task { await host.start(in: workspace) }
        await eventually { workspace.readCount == 1 }
        await host.stopAll()
        let second = Task { await host.start(in: workspace) }
        await eventually { workspace.readCount == 2 }
        gate.open()
        await first.value
        await second.value

        await eventually { host.health(ModuleID("dev.one")) == .ready }
        try await Task.sleep(for: .milliseconds(30))
        #expect(log.made("dev.one") == 1)
        #expect(log.violations.isEmpty)
    }

    @Test func twoReloadsAtOnceStartTheModuleOnce() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.one", name: "One", log: log)]), sleep: timer.sleep)
        await host.start(in: ScriptedListWorkspace(failFirst: true))
        #expect(host.loadFailure != nil)

        async let a: Void = host.reload()
        async let b: Void = host.reload()
        _ = await (a, b)

        await eventually { host.health(ModuleID("dev.one")) == .ready }
        try await Task.sleep(for: .milliseconds(30))
        #expect(log.made("dev.one") == 1)
        #expect(log.violations.isEmpty)
    }
}
