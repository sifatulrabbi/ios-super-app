import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// The host tells the app about every failed start, once each and as soon as it fails, with the account it ran in.
@MainActor struct ModuleFailureEventTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    @Test(.timeLimit(.minutes(1))) func eachFailedStartIsReportedOnceIncludingARepeatAfterRetry() async throws {
        let id = ModuleID("dev.flaky")
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.flaky", name: "Flaky", log: log) { .fail }]), sleep: timer.sleep)
        let events = Mutex<[String]>([])
        let (reports, report) = AsyncStream.makeStream(of: String.self)
        host.onModuleFailure = { id, failure, _ in
            let event = "\(id.rawValue):\(failure.code.rawValue)"
            events.withLock { $0.append(event) }
            report.yield(event)
        }
        var nextReport = reports.makeAsyncIterator()

        await host.start(in: FakeWorkspace(enabled: ["dev.flaky"]))
        #expect(await nextReport.next() == "dev.flaky:startup_failed")
        // The report comes while the failed instance's stop() still runs, and Retry is ignored until then (ISA-47).
        await whenObserved { host.health(id) == .failed(ModuleFailure(.startupFailed)) }
        host.retry(id)
        #expect(await nextReport.next() == "dev.flaky:startup_failed")
        await whenObserved { host.health(id) == .failed(ModuleFailure(.startupFailed)) }

        #expect(events.withLock { $0 } == ["dev.flaky:startup_failed", "dev.flaky:startup_failed"])
    }

    /// ISA-47: the test above once retried as soon as the first report arrived. The report comes when the start fails,
    /// before the instance's stop() returns, and Retry is ignored until it has; when stop() was slow to return under a full
    /// parallel run, the retry was dropped and the second report never came. Holding stop() here makes that order certain.
    @Test(.timeLimit(.minutes(1))) func theReportArrivesBeforeTheFailedModuleCanBeRetried() async throws {
        let id = ModuleID("dev.flaky")
        let stopHeld = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.flaky", name: "Flaky", log: log, stopGate: stopHeld) { .fail }]), sleep: timer.sleep)
        let (reports, report) = AsyncStream.makeStream(of: String.self)
        host.onModuleFailure = { id, failure, _ in report.yield("\(id.rawValue):\(failure.code.rawValue)") }
        var nextReport = reports.makeAsyncIterator()

        await host.start(in: FakeWorkspace(enabled: ["dev.flaky"]))
        #expect(await nextReport.next() == "dev.flaky:startup_failed")
        #expect(host.health(id) == .stopping(ModuleFailure(.startupFailed)), "Reported while stop() still runs")
        host.retry(id)

        stopHeld.open()
        await whenObserved { host.health(id) == .failed(ModuleFailure(.startupFailed)) }
        #expect(log.made("dev.flaky") == 1, "The retry made during stop() was ignored")

        host.retry(id)
        #expect(await nextReport.next() == "dev.flaky:startup_failed", "A retry once the module shows failed runs")
        #expect(log.made("dev.flaky") == 2)
    }

    @Test(.timeLimit(.minutes(1))) func aSuccessfulStartReportsNothing() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.fine", name: "Fine", log: log)]), sleep: timer.sleep)
        let events = Mutex(0)
        host.onModuleFailure = { _, _, _ in events.withLock { $0 += 1 } }

        await host.start(in: FakeWorkspace(enabled: ["dev.fine"]))
        await whenObserved { host.health(ModuleID("dev.fine")) == .ready }

        #expect(events.withLock { $0 } == 0)
    }

    /// From the ISA-28 review: a timed-out module that never returns was never reported, because the event waited for it.
    @Test func aHungModuleIsReportedWhenItTimesOutNotWhenItFinallyReturns() async throws {
        let released = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.hung", name: "Hung", log: log) { .ignoreCancellationUntil(released) }]), sleep: timer.sleep)
        let events = Mutex<[String]>([])
        host.onModuleFailure = { id, failure, _ in events.withLock { $0.append(failure.code.rawValue) } }

        await host.start(in: FakeWorkspace(enabled: ["dev.hung"]))
        await eventually { timer.limitRequests >= 1 }
        timer.fire()
        await eventually { events.withLock { $0 } == ["startup_timeout"] }

        released.open()
        await eventually { if case .failed = host.health(ModuleID("dev.hung")) { true } else { false } }
        #expect(events.withLock { $0 } == ["startup_timeout"], "Reported once, not again when it finally stopped")
    }

    /// From the ISA-28 review: the account was read when the event fired, so a switch in between tagged the wrong one.
    @Test func theFailureCarriesTheAccountItsStartRanIn() async throws {
        let release = Gate()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.late", name: "Late", log: log) { .registerEchoThenWaitFor(release) }]), sleep: timer.sleep)
        let accounts = Mutex<[String]>([])
        host.onModuleFailure = { _, _, account in accounts.withLock { $0.append(account.workspaceID) } }
        let first = FakeWorkspace(enabled: ["dev.late"])

        await host.start(in: first)
        await eventually { timer.limitRequests >= 1 }
        timer.fire()
        await eventually { accounts.withLock { $0.count } == 1 }

        #expect(accounts.withLock { $0 } == [first.account.workspaceID])
        release.open()
    }
}
