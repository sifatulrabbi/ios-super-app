import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// The host tells the app about every failed start, once each, so the diagnostic log never misses a quick repeat.
@MainActor struct ModuleFailureEventTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    @Test func eachFailedStartIsReportedOnceIncludingARepeatAfterRetry() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.flaky", name: "Flaky", log: log) { .fail }]), sleep: timer.sleep)
        let events = Mutex<[String]>([])
        host.onModuleFailure = { id, failure in events.withLock { $0.append("\(id.rawValue):\(failure.code.rawValue)") } }

        await host.start(in: FakeWorkspace(enabled: ["dev.flaky"]))
        await eventually { events.withLock { $0.count } == 1 }
        host.retry(ModuleID("dev.flaky"))
        await eventually { events.withLock { $0.count } == 2 }

        #expect(events.withLock { $0 } == ["dev.flaky:startup_failed", "dev.flaky:startup_failed"])
    }

    @Test func aSuccessfulStartReportsNothing() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.fine", name: "Fine", log: log)]), sleep: timer.sleep)
        let events = Mutex(0)
        host.onModuleFailure = { _, _ in events.withLock { $0 += 1 } }

        await host.start(in: FakeWorkspace(enabled: ["dev.fine"]))
        await eventually { host.health(ModuleID("dev.fine")) == .ready }

        #expect(events.withLock { $0 } == 0)
    }
}
