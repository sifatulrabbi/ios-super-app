import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

@MainActor struct ModuleHostTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), sleep: timer.sleep)
    }

    @Test func startsEveryEnabledModuleAndMarksItReady() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log), .scripted(id: "dev.two", name: "Two", log: log)])
        await host.start(in: FakeWorkspace(enabled: ["dev.one", "dev.two"]))

        await eventually { host.tiles.allSatisfy { $0.health == .ready } }
        #expect(host.tiles.map(\.descriptor.id.rawValue) == ["dev.one", "dev.two"])
        #expect(host.module(ModuleID("dev.one")) != nil)
    }

    @Test func givesEachModuleOnlyItsOwnAccountSafeContext() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log), .scripted(id: "dev.two", name: "Two", log: log)])
        let workspace = FakeWorkspace(enabled: ["dev.one", "dev.two"])
        await host.start(in: workspace)
        await eventually { host.tiles.allSatisfy { $0.health == .ready } }

        let one = try #require(log.context("dev.one"))
        #expect(one.moduleID == ModuleID("dev.one"))
        #expect(one.account == workspace.account)
        #expect(one.storage.rootURL == workspace.root.appendingPathComponent("dev.one", isDirectory: true))
        #expect(log.context("dev.two")?.storage.rootURL != one.storage.rootURL)
    }

    @Test func returnsBeforeASlowModuleFinishesStarting() async throws {
        let gate = Gate()
        let host = try host([.scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(gate) }])
        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))

        #expect(host.health(ModuleID("dev.slow")) == .starting)
        gate.open()
        await eventually { host.health(ModuleID("dev.slow")) == .ready }
    }

    @Test func aFailureOrSlowStartDoesNotHoldBackAnotherModule() async throws {
        let gate = Gate()
        let host = try host([
            .scripted(id: "dev.broken", name: "Broken", log: log) { .fail },
            .scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(gate) },
            .scripted(id: "dev.fine", name: "Fine", log: log),
        ])
        await host.start(in: FakeWorkspace(enabled: ["dev.broken", "dev.slow", "dev.fine"]))

        await eventually { host.health(ModuleID("dev.fine")) == .ready }
        await eventually { host.health(ModuleID("dev.broken")) == .failed(ModuleFailure(.startupFailed)) }
        #expect(host.health(ModuleID("dev.slow")) == .starting)
        #expect(log.stopped("dev.broken") == 1)
        gate.open()
        await eventually { host.health(ModuleID("dev.slow")) == .ready }
    }

    @Test func timesOutAfterThirtySecondsCancelsTheStartAndStopsTheModule() async throws {
        let gate = Gate()
        let host = try host([.scripted(id: "dev.hang", name: "Hang", log: log) { .waitFor(gate) }])
        await host.start(in: FakeWorkspace(enabled: ["dev.hang"]))
        await eventually { timer.limitRequests == 1 }

        #expect(timer.requested.filter { $0 == .seconds(30) } == [.seconds(30)], "One 30 s startup limit; the 10 s ones bound state reads")
        timer.fire()
        await eventually { host.health(ModuleID("dev.hang")) == .failed(ModuleFailure(.startupTimeout)) }
        #expect(log.stopped("dev.hang") == 1)
        #expect(host.module(ModuleID("dev.hang")) == nil)
    }

    @Test func retryWaitsUntilATimedOutStartHasReallyExited() async throws {
        let stuck = Gate()
        let attempts = Mutex(0)
        let host = try host([.scripted(id: "dev.stuck", name: "Stuck", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .ignoreCancellationUntil(stuck) : .succeed
        }])
        let id = ModuleID("dev.stuck")
        await host.start(in: FakeWorkspace(enabled: ["dev.stuck"]))
        await eventually { timer.limitRequests == 1 }
        timer.fire()

        await eventually { host.health(id) == .stopping(ModuleFailure(.startupTimeout)) }
        host.retry(id)
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.stuck") == 1, "Retry must not start a second copy while the first is still running")
        #expect(log.stopped("dev.stuck") == 0)

        stuck.open()
        await eventually { host.health(id) == .failed(ModuleFailure(.startupTimeout)) }
        #expect(log.stopped("dev.stuck") == 1)

        host.retry(id)
        await eventually { host.health(id) == .ready }
        #expect(log.made("dev.stuck") == 2, "Retry builds a fresh instance")
    }

    @Test func retryAfterAFailureStartsAFreshInstance() async throws {
        let attempts = Mutex(0)
        let host = try host([.scripted(id: "dev.flaky", name: "Flaky", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .fail : .succeed
        }])
        let id = ModuleID("dev.flaky")
        await host.start(in: FakeWorkspace(enabled: ["dev.flaky"]))
        await eventually { host.health(id) == .failed(ModuleFailure(.startupFailed)) }

        host.retry(id)
        await eventually { host.health(id) == .ready }
        #expect(log.made("dev.flaky") == 2)
    }

    @Test func retryIsIgnoredUnlessTheModuleFailed() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        let id = ModuleID("dev.one")
        await host.start(in: FakeWorkspace(enabled: ["dev.one"]))
        await eventually { host.health(id) == .ready }

        host.retry(id)
        try await Task.sleep(for: .milliseconds(20))
        #expect(host.health(id) == .ready)
        #expect(log.made("dev.one") == 1)
    }

    @Test func neverBuildsADisabledModule() async throws {
        let host = try host([.scripted(id: "dev.on", name: "On", log: log), .scripted(id: "dev.off", name: "Off", log: log)])
        await host.start(in: FakeWorkspace(enabled: ["dev.on"]))
        await eventually { host.health(ModuleID("dev.on")) == .ready }

        #expect(host.tiles.map(\.descriptor.id.rawValue) == ["dev.on"])
        #expect(log.made("dev.off") == 0)
        host.retry(ModuleID("dev.off"))
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.off") == 0)
    }

    @Test func storageFailureFailsOnlyThatModuleWithoutBuildingIt() async throws {
        let host = try host([.scripted(id: "dev.disk", name: "Disk", log: log), .scripted(id: "dev.fine", name: "Fine", log: log)])
        await host.start(in: FakeWorkspace(enabled: ["dev.disk", "dev.fine"], failingStorage: ["dev.disk"]))

        await eventually { host.health(ModuleID("dev.disk")) == .failed(ModuleFailure(.storageUnavailable)) }
        await eventually { host.health(ModuleID("dev.fine")) == .ready }
        #expect(log.made("dev.disk") == 0)
    }

    @Test func storageFailureCarriesTheReasonTheWorkspaceGave() async throws {
        struct Detailed: ModuleWorkspace {
            let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
            func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { Set(descriptors.map(\.id)) }
            func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL {
                throw ModuleFailure(.storageUnavailable, message: "Found data-v2; this build reads data-v1")
            }
            func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { MemorySettingsStorage() }
        }
        let host = try host([.scripted(id: "dev.disk", name: "Disk", log: log)])
        await host.start(in: Detailed())

        await eventually { host.health(ModuleID("dev.disk")) == .failed(ModuleFailure(.storageUnavailable)) }
        if case .failed(let failure) = host.health(ModuleID("dev.disk")) {
            #expect(failure.message == "Found data-v2; this build reads data-v1")
        }
    }

    @Test func aFailedEnabledListReadShowsAnErrorThatReloadClears() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        let workspace = FakeWorkspace(enabled: nil)
        await host.start(in: workspace)

        #expect(host.loadFailure == ModuleFailure(.stateUnavailable))
        #expect(host.tiles.isEmpty)
        #expect(log.made("dev.one") == 0)

        workspace.setEnabled(["dev.one"])
        await host.reload()
        #expect(host.loadFailure == nil)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
    }

    @Test func stopAllCancelsStartingModulesAndStopsReadyOnes() async throws {
        let gate = Gate()
        let host = try host([
            .scripted(id: "dev.ready", name: "Ready", log: log),
            .scripted(id: "dev.starting", name: "Starting", log: log) { .waitFor(gate) },
        ])
        await host.start(in: FakeWorkspace(enabled: ["dev.ready", "dev.starting"]))
        await eventually { host.health(ModuleID("dev.ready")) == .ready }

        await host.stopAll()

        #expect(host.tiles.isEmpty)
        #expect(log.stopped("dev.ready") == 1)
        #expect(log.stopped("dev.starting") == 1)
        #expect(host.module(ModuleID("dev.ready")) == nil)
    }

    @Test func stopAllGivesUpOnAModuleThatIgnoresCancellationAndStillStopsItWhenItExits() async throws {
        let stuck = Gate()
        let host = try host([.scripted(id: "dev.stuck", name: "Stuck", log: log) { .ignoreCancellationUntil(stuck) }])
        await host.start(in: FakeWorkspace(enabled: ["dev.stuck"]))
        await eventually { timer.limitRequests == 1 }

        let stopping = Task { await host.stopAll() }
        await eventually { timer.limitRequests == 2 }
        #expect(timer.requested.last == .seconds(30), "stopAll waits at most the startup limit")
        timer.fire()
        await stopping.value
        #expect(host.tiles.isEmpty)
        #expect(log.stopped("dev.stuck") == 0)

        stuck.open()
        await eventually { log.stopped("dev.stuck") == 1 }
    }

    @Test func startingTheSameWorkspaceAgainDoesNotStartModulesTwice() async throws {
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        await host.start(in: workspace)
        await host.start(in: workspace)

        await eventually { host.health(ModuleID("dev.one")) == .ready }
        #expect(log.made("dev.one") == 1)
        #expect(workspace.enabledReads == 1)
    }

    // MARK: Found in the review of the lane rewrite

    @Test func aFailedStartShowsStoppingWhileItsStopRunsAndRetryWaits() async throws {
        let stopHeld = Gate()
        let host = try host([.scripted(id: "dev.broken", name: "Broken", log: log, stopGate: stopHeld) { .fail }])
        let id = ModuleID("dev.broken")
        await host.start(in: FakeWorkspace(enabled: ["dev.broken"]))

        await eventually { host.health(id) == .stopping(ModuleFailure(.startupFailed)) }
        host.retry(id)
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.broken") == 1)

        stopHeld.open()
        await eventually { host.health(id) == .failed(ModuleFailure(.startupFailed)) }
    }

    @Test func aStartThatFinishesAsTheLimitRunsOutCountsAsReady() async throws {
        // A sleep that ignores cancellation, so the limit always "runs out" a moment after the instant start has finished.
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.quick", name: "Quick", log: log)]), sleep: { duration in
            await Task.detached { try? await Task.sleep(for: .milliseconds(20)) }.value
        })
        await host.start(in: FakeWorkspace(enabled: ["dev.quick"]))

        await eventually { host.health(ModuleID("dev.quick")) == .ready }
        #expect(log.stopped("dev.quick") == 0)
    }

    @Test func aStalledEnabledListReadIsBoundedAndStopAllStillReturns() async throws {
        final class StalledWorkspace: ModuleWorkspace {
            let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
            let gate = Gate()
            func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> {
                await gate.waitIgnoringCancellation()
                return Set(descriptors.map(\.id))
            }
            func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { FileManager.default.temporaryDirectory }
            func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { MemorySettingsStorage() }
        }
        let workspace = StalledWorkspace()
        let host = try host([.scripted(id: "dev.one", name: "One", log: log)])

        let starting = Task { await host.start(in: workspace) }
        await eventually { timer.requested.contains(.seconds(10)) }
        timer.fire()
        await starting.value
        #expect(host.loadFailure == ModuleFailure(.stateUnavailable))

        await host.stopAll()
        workspace.gate.open()
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.one") == 0)
    }
}
