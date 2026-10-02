import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// The host tells the app about every failed start, once each and as soon as it fails, with the account it ran in.
@MainActor struct ModuleFailureEventTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    @Test func eachFailedStartIsReportedOnceIncludingARepeatAfterRetry() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.flaky", name: "Flaky", log: log) { .fail }]), sleep: timer.sleep)
        let events = Mutex<[String]>([])
        host.onModuleFailure = { id, failure, _ in events.withLock { $0.append("\(id.rawValue):\(failure.code.rawValue)") } }

        await host.start(in: FakeWorkspace(enabled: ["dev.flaky"]))
        await eventually { events.withLock { $0.count } == 1 }
        host.retry(ModuleID("dev.flaky"))
        await eventually { events.withLock { $0.count } == 2 }

        #expect(events.withLock { $0 } == ["dev.flaky:startup_failed", "dev.flaky:startup_failed"])
    }

    @Test func aSuccessfulStartReportsNothing() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.fine", name: "Fine", log: log)]), sleep: timer.sleep)
        let events = Mutex(0)
        host.onModuleFailure = { _, _, _ in events.withLock { $0 += 1 } }

        await host.start(in: FakeWorkspace(enabled: ["dev.fine"]))
        await eventually { host.health(ModuleID("dev.fine")) == .ready }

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
