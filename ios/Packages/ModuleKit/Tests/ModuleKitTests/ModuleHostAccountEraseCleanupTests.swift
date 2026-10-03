import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// Erasing an account runs every module's external cleanup for it (ISA-33): all of them, best effort, one at a time per
/// module behind anything still running in that module's lane.
@MainActor struct ModuleHostAccountEraseCleanupTests {
    let log = ModuleLog()
    let timer = ManualTimer()
    let erased = AccountContext(workosUserID: "user_erased", workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ")

    private struct CleanupFailed: Error {}

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), sleep: timer.sleep)
    }

    private func entry(_ id: String, stopGate: Gate? = nil, cleanup: (@Sendable (AccountContext) async throws -> Void)?) -> ModuleEntry {
        let scripted = ModuleEntry.scripted(id: id, name: id, log: log, stopGate: stopGate)
        return ModuleEntry(descriptor: scripted.descriptor, cleanupExternalData: cleanup, make: scripted.make)
    }

    @Test func everyModulesCleanupRunsForTheErasedAccountEvenWhenOneThrows() async throws {
        let calls = Mutex<[String: [AccountContext]]>([:])
        let host = try host([
            entry("dev.a") { account in calls.withLock { $0["dev.a", default: []].append(account) } },
            entry("dev.b") { account in
                calls.withLock { $0["dev.b", default: []].append(account) }
                throw CleanupFailed()
            },
            entry("dev.c") { account in calls.withLock { $0["dev.c", default: []].append(account) } },
            entry("dev.none", cleanup: nil),
        ])

        let problems = await host.cleanUpExternalData(for: erased)

        #expect(calls.withLock { $0 } == ["dev.a": [erased], "dev.b": [erased], "dev.c": [erased]], "Each ran once, for that account only")
        #expect(problems == [ModuleID("dev.b"): .failed])
        #expect(log.made("dev.a") == 0, "No module instance is built to clean up")
    }

    /// ISA-68: the erase reports through its result only. The app logs that result itself, without the erased account's
    /// workspace ID; the Clear Data callback would log it a second time, tied to the account being purged.
    @Test(.timeLimit(.minutes(1))) func theEraseNeverCallsTheClearDataReport() async throws {
        let host = try host([entry("dev.b") { _ in throw CleanupFailed() }])
        let heard = Mutex(0)
        host.onExternalCleanupProblem = { _, _, _ in heard.withLock { $0 += 1 } }

        let problems = await host.cleanUpExternalData(for: erased)

        #expect(problems == [ModuleID("dev.b"): .failed])
        #expect(heard.withLock { $0 } == 0)
    }

    /// The erased account is never open, and a module it had turned off may still have left data outside its folder.
    @Test func runsWithNoWorkspaceOpenAndForModulesAnotherAccountHasDisabled() async throws {
        let ran = Mutex<[String]>([])
        let host = try host([entry("dev.off") { _ in ran.withLock { $0.append("dev.off") } }])
        let other = FakeWorkspace(enabled: [])
        await host.start(in: other)
        await host.stopAll()

        let problems = await host.cleanUpExternalData(for: erased)

        #expect(problems.isEmpty)
        #expect(ran.withLock { $0 } == ["dev.off"])
    }

    /// A cleanup that never returns must not hold up the erase: the wait is bounded and the module is reported.
    @Test func aCleanupThatHangsIsReportedAsTimedOutAndTheOthersStillCount() async throws {
        let hang = Gate()
        let host = try host([
            entry("dev.hang") { _ in await hang.waitIgnoringCancellation() },
            entry("dev.ok") { _ in },
        ])

        let cleaning = Task { await host.cleanUpExternalData(for: erased) }
        await eventually { timer.limitRequests == 1 }
        timer.fire()

        #expect(await cleaning.value == [ModuleID("dev.hang"): .timedOut])
        hang.open()
    }

    /// From the ISA-33 review: a timed-out cleanup is cancelled, and one that ignores the cancellation still holds its
    /// lane, so the module's next start waits for it and then goes ahead.
    @Test func aTimedOutCleanupIsCancelledAndALaterStartWaitsBehindItThenProceeds() async throws {
        let hang = Gate()
        let cancelled = Mutex(false)
        let host = try host([entry("dev.slow") { _ in
            await withTaskCancellationHandler { await hang.waitIgnoringCancellation() } onCancel: { cancelled.withLock { $0 = true } }
        }])

        let cleaning = Task { await host.cleanUpExternalData(for: erased) }
        await eventually { timer.limitRequests == 1 }
        timer.fire()
        #expect(await cleaning.value == [ModuleID("dev.slow"): .timedOut])
        #expect(cancelled.withLock { $0 }, "The cleanup was told to stop")

        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))
        try await Task.sleep(for: .milliseconds(20))
        #expect(log.made("dev.slow") == 0, "The start waits behind the cleanup still running")
        #expect(host.health(ModuleID("dev.slow")) == .starting)
        hang.open()

        await eventually { host.health(ModuleID("dev.slow")) == .ready }
        #expect(log.made("dev.slow") == 1)
        #expect(log.violations.isEmpty)
    }

    /// Like Clear Data, a cleanup runs in the module's lane, so it never overlaps a stop that ran past stopAll's limit.
    @Test func aCleanupWaitsForAModuleStillStoppingSoNoInstanceIsLiveWhileItRuns() async throws {
        let stopHeld = Gate()
        let liveAtCleanup = Mutex(-1)
        let host = try host([entry("dev.stuck", stopGate: stopHeld) { [log] _ in liveAtCleanup.withLock { $0 = log.live("dev.stuck") } }])
        await host.start(in: FakeWorkspace(enabled: ["dev.stuck"]))
        await eventually { host.health(ModuleID("dev.stuck")) == .ready }
        let stopping = Task { await host.stopAll() }
        await eventually { timer.limitRequests == 2 }
        timer.fire()
        await stopping.value

        let cleaning = Task { await host.cleanUpExternalData(for: erased) }
        try await Task.sleep(for: .milliseconds(20))
        #expect(liveAtCleanup.withLock { $0 } == -1, "Not yet: the stop is still running")
        stopHeld.open()

        #expect(await cleaning.value.isEmpty)
        #expect(liveAtCleanup.withLock { $0 } == 0)
        #expect(log.violations.isEmpty)
    }
}
