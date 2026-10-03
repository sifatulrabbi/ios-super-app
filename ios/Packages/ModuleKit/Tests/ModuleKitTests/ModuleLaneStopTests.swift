import Foundation
import Synchronization
import Testing
import ModuleKit
@testable import ModuleHost

/// A stop request makes every start asked for before it stale. Each test pins one of the lane's three checks on its own:
/// the other two would hide a broken one, so each test builds the one path where only that check stands in the way. One
/// more test pins the other side: a start never makes another start stale.
@MainActor struct ModuleLaneStopTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    /// Counts storage preparations and confirmed starts. The first preparation can be held, ignoring cancellation.
    final class CountingWorkspace: CountsStorageStarted {
        let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        private let firstPreparation: Gate?
        private let state = Mutex<(prepared: Int, started: Int)>((0, 0))

        init(holdingFirstPreparationUntil gate: Gate? = nil) { firstPreparation = gate }

        var preparedCount: Int { state.withLock { $0.prepared } }
        var startedCount: Int { state.withLock { $0.started } }

        func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { Set(descriptors.map(\.id)) }
        func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { FileManager.default.temporaryDirectory }
        func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { MemorySettingsStorage() }

        func prepareStorage(for descriptor: ModuleDescriptor, migration: ModuleStorageMigration?) async throws -> URL {
            let count = state.withLock { $0.prepared += 1; return $0.prepared }
            if count == 1, let firstPreparation { await firstPreparation.waitIgnoringCancellation() }
            return FileManager.default.temporaryDirectory
        }

        func storageStarted(for descriptor: ModuleDescriptor) async { state.withLock { $0.started += 1 } }
    }

    /// Starts the module again and waits until that start has finished. The lane runs in order, so everything queued before
    /// has finished too.
    private func restartAndSettle(_ host: ModuleHost, in workspace: CountingWorkspace, _ id: ModuleID, startedCount count: Int) async {
        await host.start(in: workspace)
        await settle(host, in: workspace, id, startedCount: count)
    }

    /// A start queued behind a slow stop, then stopped again before it ran, is skipped: it never even prepares storage.
    @Test(.timeLimit(.minutes(1))) func aStartQueuedBeforeAStopRequestNeverRuns() async throws {
        let stopHeld = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.one", name: "One", log: log, stopGate: stopHeld)]), sleep: timer.sleep)
        let id = ModuleID("dev.one")
        let workspace = CountingWorkspace()
        await host.start(in: workspace)
        await settle(host, in: workspace, id, startedCount: 1)

        // Timer 1 is the module's startup limit; timer 2 is stopAll's bounded wait for the held stop.
        let firstStop = Task { await host.stopAll() }
        await eventually { timer.limitRequests == 2 }
        timer.fire()
        await firstStop.value
        // This start queues behind the held stop; the next stopAll comes before it can run.
        await host.start(in: workspace)
        let secondStop = Task { await host.stopAll() }
        await eventually { timer.limitRequests == 3 }
        timer.fire()
        await secondStop.value
        stopHeld.open()

        await restartAndSettle(host, in: workspace, id, startedCount: 2)
        #expect(workspace.preparedCount == 2, "Only the first start and the restart prepared storage")
        #expect(workspace.startedCount == 2)
        #expect(log.made("dev.one") == 2)
        #expect(log.violations.isEmpty)
    }

    /// A storage preparation that ignores cancellation still finishes after the stop; the stale start then builds nothing.
    @Test(.timeLimit(.minutes(1))) func aStartStoppedDuringAPreparationThatIgnoresCancellationBuildsNothing() async throws {
        let preparing = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.one", name: "One", log: log)]), sleep: timer.sleep)
        let id = ModuleID("dev.one")
        let workspace = CountingWorkspace(holdingFirstPreparationUntil: preparing)
        await host.start(in: workspace)
        await eventually { workspace.preparedCount == 1 }

        // The preparation holds the lane, so stopAll gives up after its own limit (the only 30 s timer so far).
        let stopping = Task { await host.stopAll() }
        await eventually { timer.limitRequests == 1 }
        timer.fire()
        await stopping.value
        preparing.open()

        await restartAndSettle(host, in: workspace, id, startedCount: 1)
        #expect(log.made("dev.one") == 1, "The stale start built no instance; only the restart did")
        #expect(workspace.startedCount == 1)
        #expect(log.violations.isEmpty)
    }

    /// Only stop requests make a start stale: a second start asked for while the first runs must not cancel it. This drives
    /// the lane directly, because the host never queues a second start while one runs (`start(in:)` for the open account
    /// returns early, and Retry needs a failed start), yet the lane must stay correct for any caller.
    @Test(.timeLimit(.minutes(1))) func aSecondStartWhileTheFirstRunsLeavesTheFirstRunning() async throws {
        let gate = Gate()
        let entry = ModuleEntry.scripted(id: "dev.one", name: "One", log: log) { .waitFor(gate) }
        let failures = Mutex<[String]>([])
        let lane = ModuleLane(
            entry: entry, startupLimit: .seconds(30), sleep: timer.sleep, loggerSubsystem: "ModuleLaneStopTests",
            router: CapabilityRouter(), systemNotifications: NoSystemNotifications(),
            onChange: {}, onReturnHome: { _ in }, onActivityTitle: { _, _ in }, onFullScreen: { _, _ in }, isFullScreen: { _ in false }, onNotificationPosted: {},
            onFailure: { id, failure, _ in failures.withLock { $0.append("\(id.rawValue):\(failure.code.rawValue)") } }
        )
        let workspace = CountingWorkspace()
        lane.enqueueStart(in: workspace)
        await eventually { log.made("dev.one") == 1 }

        lane.enqueueStart(in: workspace)
        gate.open()
        await lane.settled()

        #expect(lane.health == .ready, "The first start finished and the second, seeing it ready, kept it")
        #expect(log.made("dev.one") == 1)
        #expect(failures.withLock { $0 } == [])
        #expect(log.violations.isEmpty)
    }

    /// A start that is cancelled by a stop request ends quietly: no failure is reported and the module never counts as started.
    @Test(.timeLimit(.minutes(1))) func aStartCancelledByAStopRequestReportsNoFailure() async throws {
        let gate = Gate()
        let attempts = Mutex(0)
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.one", name: "One", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .waitFor(gate) : .succeed
        }]), sleep: timer.sleep)
        let failures = Mutex<[String]>([])
        host.onModuleFailure = { id, failure, _ in failures.withLock { $0.append("\(id.rawValue):\(failure.code.rawValue)") } }
        let id = ModuleID("dev.one")
        let workspace = CountingWorkspace()
        await host.start(in: workspace)
        // The instance is built and its start is running (both happen in one main-actor step), so the stop cancels it
        // rather than skipping it.
        await eventually { log.made("dev.one") == 1 }

        // Nothing here fires the timer, so stopAll returns only once the queued stop has run, which is after the
        // cancelled start's whole lane operation: anything it would ever count or report has happened by now.
        await host.stopAll()
        #expect(failures.withLock { $0 } == [], "A stop is not a failed start")
        #expect(workspace.startedCount == 0, "A cancelled start never counts as started")

        await restartAndSettle(host, in: workspace, id, startedCount: 1)
        #expect(failures.withLock { $0 } == [], "The restart started cleanly and nothing was reported late")
        #expect(workspace.startedCount == 1, "Only the restart counts as started")
        #expect(log.violations.isEmpty)
        gate.open()
    }
}
