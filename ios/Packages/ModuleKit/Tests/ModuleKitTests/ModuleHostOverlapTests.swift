import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// Regression tests from the PR #13 review: every path that could leave two instances of one module running at once.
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

        func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> {
            let read = reads.withLock { $0 += 1; return $0 }
            if failFirst, read == 1 { throw ScriptError() }
            if let gate { try await gate.wait() } else { try await Task.sleep(for: .milliseconds(30)) }
            return Set(descriptors.map(\.id))
        }

        func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { FileManager.default.temporaryDirectory }
    }

    private func liveInstances(_ id: String) -> Int { log.made(id) - log.stopped(id) }

    @Test func aRestartWaitsForAnAbandonedStartAndIgnoresItsLateResult() async throws {
        let stuck = Gate()
        let attempts = Mutex(0)
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.stuck", name: "Stuck", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .ignoreCancellationUntil(stuck) : .succeed
        }]), sleep: timer.sleep)
        let id = ModuleID("dev.stuck")
        let workspace = FakeWorkspace(enabled: ["dev.stuck"])
        await host.start(in: workspace)
        await eventually { timer.requested.count == 1 }
        let stopping = Task { await host.stopAll() }
        await eventually { timer.requested.count == 2 }
        timer.fire()
        await stopping.value

        await host.start(in: workspace)
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.stuck") == 1, "The restart must not build a second instance while the first start is still running")
        #expect(host.health(id) == .starting)

        stuck.open()
        await eventually { host.health(id) == .ready }
        #expect(log.made("dev.stuck") == 2)
        #expect(liveInstances("dev.stuck") == 1)
        host.retry(id)
        try await Task.sleep(for: .milliseconds(20))
        #expect(liveInstances("dev.stuck") == 1)
    }

    @Test func aRestartGivesUpAfterTheLimitIfTheOldStartNeverExits() async throws {
        let stuck = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.stuck", name: "Stuck", log: log) { .ignoreCancellationUntil(stuck) }]), sleep: timer.sleep)
        let id = ModuleID("dev.stuck")
        let workspace = FakeWorkspace(enabled: ["dev.stuck"])
        await host.start(in: workspace)
        await eventually { timer.requested.count == 1 }
        let stopping = Task { await host.stopAll() }
        await eventually { timer.requested.count == 2 }
        timer.fire()
        await stopping.value

        await host.start(in: workspace)
        await eventually { timer.requested.count == 3 }
        timer.fire()
        await eventually { host.health(id) == .failed(ModuleFailure(.startupTimeout)) }
        #expect(log.made("dev.stuck") == 1)

        stuck.open()
        await eventually { log.stopped("dev.stuck") == 1 }
        host.retry(id)
        await eventually { log.made("dev.stuck") == 2 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(liveInstances("dev.stuck") == 1)
    }

    /// Found in the second review of PR #13: a ready module was stopped only after stopAll's wait, so a start during that wait built a second copy.
    @Test func aStartDuringStopAllsWaitWaitsForTheReadyModuleToStop() async throws {
        let stuck = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([
            .scripted(id: "dev.ready", name: "Ready", log: log),
            .scripted(id: "dev.stuck", name: "Stuck", log: log) { .ignoreCancellationUntil(stuck) },
        ]), sleep: timer.sleep)
        let workspace = FakeWorkspace(enabled: ["dev.ready", "dev.stuck"])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.ready")) == .ready }

        let stopping = Task { await host.stopAll() }
        await eventually { log.stopped("dev.ready") == 1 }
        await host.start(in: workspace)

        await eventually { host.health(ModuleID("dev.ready")) == .ready }
        #expect(liveInstances("dev.ready") == 1)
        timer.fire()
        stuck.open()
        await stopping.value
    }

    @Test func stopAllDoesNotWaitOutTheLimitForAStartStillWaitingOnEarlierWork() async throws {
        let stuck = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.stuck", name: "Stuck", log: log) { .ignoreCancellationUntil(stuck) }]), sleep: timer.sleep)
        let workspace = FakeWorkspace(enabled: ["dev.stuck"])
        await host.start(in: workspace)
        await eventually { timer.requested.count == 1 }
        let firstStop = Task { await host.stopAll() }
        await eventually { timer.requested.count == 2 }
        timer.fire()
        await firstStop.value

        await host.start(in: workspace)
        await eventually { timer.requested.count == 3 }
        let done = Mutex(false)
        let secondStop = Task { await host.stopAll(); done.withLock { $0 = true } }

        await eventually { done.withLock { $0 } }
        await secondStop.value
        stuck.open()
    }

    @Test func stopAllDuringTheEnabledListReadStartsNothingFromThatRead() async throws {
        let gate = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.one", name: "One", log: log)]), sleep: timer.sleep)
        let workspace = ScriptedListWorkspace(gate: gate)

        let first = Task { await host.start(in: workspace) }
        try await Task.sleep(for: .milliseconds(20))
        await host.stopAll()
        let second = Task { await host.start(in: workspace) }
        try await Task.sleep(for: .milliseconds(20))
        gate.open()
        await first.value
        await second.value

        await eventually { host.health(ModuleID("dev.one")) == .ready }
        try await Task.sleep(for: .milliseconds(30))
        #expect(log.made("dev.one") == 1)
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
    }
}
