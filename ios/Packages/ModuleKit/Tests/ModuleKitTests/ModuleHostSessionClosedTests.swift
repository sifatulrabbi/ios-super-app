import Foundation
import Testing
import ModuleKit
import ModuleHost

/// ISA-84: when the shell closes one of a module's sessions (from Recents, or by replacing it), the module hears
/// `sessionDidClose` with that session's ID, once, in its lane, so it can let go of what it held for it (a web view, say)
/// without waiting for its next screen or its stop.
///
/// "Exactly once" is proven with a barrier, not a wait: a later `deliver` returns once its hook has run, and a lane runs
/// its calls first in, first out, so everything queued before it has run too.
@MainActor struct ModuleHostSessionClosedTests {
    let timer = ManualTimer()
    let log = LifecycleLog()
    static let hookLimit: Duration = .seconds(5)

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), lifecycleLimit: Self.hookLimit, sleep: timer.sleep)
    }

    private var hookTimers: Int { timer.requested.filter { $0 == Self.hookLimit }.count }

    private func readyHost(_ entries: [ModuleEntry], enabled: Set<String>, workspace: FakeWorkspace? = nil) async throws -> (ModuleHost, FakeWorkspace) {
        let host = try host(entries)
        let workspace = workspace ?? FakeWorkspace(enabled: enabled)
        await host.start(in: workspace)
        await whenObserved { enabled.allSatisfy { host.health(ModuleID($0)) == .ready } }
        return (host, workspace)
    }

    private func openSession(_ id: String, in host: ModuleHost) async throws -> String {
        await host.open(ModuleID(id))
        return try #require(host.session(for: ModuleID(id))).id
    }

    /// dev.one, ready, with an open session and its first instance's background hook running and held at the returned
    /// gate, so whatever is queued next waits in the lane behind it.
    private func sessionBehindAHeldBackgroundHook() async throws -> (host: ModuleHost, session: String, held: Gate) {
        let held = Gate()
        let (host, _) = try await readyHost([.lifecycle(id: "dev.one", log: log) { event, instance in event == "background" && instance == 1 ? .ignoreCancellationUntil(held) : .returns }], enabled: ["dev.one"])
        let session = try await openSession("dev.one", in: host)
        Task { await host.deliver(.didEnterBackground) }
        await eventually { log.events["dev.one#1"] == ["background"] }
        return (host, session, held)
    }

    @Test(.timeLimit(.minutes(1))) func closingASessionFromRecentsTellsTheModuleOnceWithItsID() async throws {
        let (host, _) = try await readyHost([.lifecycle(id: "dev.one", log: log)], enabled: ["dev.one"])
        let session = try await openSession("dev.one", in: host)

        await host.closeSession(session)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events["dev.one#1"] == ["closed:\(session)", "memoryWarning"])
        #expect(host.recents.isEmpty)
        #expect(host.health(ModuleID("dev.one")) == .ready)
        #expect(log.violations.isEmpty)
    }

    /// Replacement: the host still holds session X, but the store has closed it (as a close whose save outlived the
    /// state-read limit, reported as failed, but then landed), so the next open gets a new session Y. The module hears
    /// that X closed.
    @Test(.timeLimit(.minutes(1))) func replacingAHeldSessionTellsTheModuleAboutTheOldOne() async throws {
        let (host, workspace) = try await readyHost([.lifecycle(id: "dev.one", log: log)], enabled: ["dev.one"])
        let first = try await openSession("dev.one", in: host)
        try await workspace.sessionStore.close(first)

        let second = try await openSession("dev.one", in: host)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(second != first)
        #expect(log.events["dev.one#1"] == ["closed:\(first)", "memoryWarning"])
        #expect(host.recents.map(\.id) == [second])
    }

    /// Reopening the same session is not a replacement: nothing is told.
    @Test(.timeLimit(.minutes(1))) func reopeningTheSameSessionTellsNothing() async throws {
        let (host, _) = try await readyHost([.lifecycle(id: "dev.one", log: log)], enabled: ["dev.one"])
        let first = try await openSession("dev.one", in: host)
        host.closeScreen()

        let again = try await openSession("dev.one", in: host)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(again == first)
        #expect(log.events["dev.one#1"] == ["memoryWarning"])
    }

    /// The close waits in the lane behind a running hook, and `closeSession` returns without waiting for it, so a slow
    /// hook never holds the host's session chain (a lock or sign-out queued behind it).
    @Test(.timeLimit(.minutes(1))) func aSessionCloseIsOrderedWithTheModulesOtherHooks() async throws {
        let (host, session, held) = try await sessionBehindAHeldBackgroundHook()

        await host.closeSession(session)
        #expect(log.events["dev.one#1"] == ["background"], "closeSession returned while the hook ahead of it still runs")
        held.open()
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events["dev.one#1"] == ["background", "closed:\(session)", "memoryWarning"])
        #expect(log.violations.isEmpty)
    }

    /// A close still waiting in the lane when a stop is asked for never runs: `stop()` lets go of everything anyway.
    @Test(.timeLimit(.minutes(1))) func aCloseWaitingBehindAHookIsDroppedByAStop() async throws {
        let (host, session, held) = try await sessionBehindAHeldBackgroundHook()
        await host.closeSession(session)

        try await host.setEnabled(false, for: ModuleID("dev.one"))
        held.open()
        // The stop was queued after the close, so once it has run, the close's turn has passed.
        await eventually { log.stopped("dev.one#1") == 1 }

        #expect(log.events["dev.one#1"] == ["background"])
        #expect(log.violations.isEmpty)
    }

    /// Turned off and on again while the close waits: when its turn comes a ready instance is there, but not the one the
    /// close was meant for, which never built a model for the closed session. Neither instance hears it.
    @Test(.timeLimit(.minutes(1))) func aCloseWaitingBehindAHookIsDroppedByARestart() async throws {
        let (host, session, held) = try await sessionBehindAHeldBackgroundHook()
        await host.closeSession(session)

        try await host.setEnabled(false, for: ModuleID("dev.one"))
        try await host.setEnabled(true, for: ModuleID("dev.one"))
        held.open()
        await eventually { log.made("dev.one") == 2 }
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events["dev.one#1"] == ["background"])
        #expect(log.events["dev.one#2"] == ["memoryWarning"])
        #expect(log.violations.isEmpty)
    }

    /// The close hook has the same limit as the others: at `lifecycleLimit` it is cancelled, the lane moves on, and the
    /// module stays ready.
    @Test(.timeLimit(.minutes(1))) func aSessionCloseHookPastTheLimitIsCancelled() async throws {
        let never = Gate()
        let (host, _) = try await readyHost([.lifecycle(id: "dev.one", log: log) { event, _ in event.hasPrefix("closed:") ? .waitFor(never) : .returns }], enabled: ["dev.one"])
        let session = try await openSession("dev.one", in: host)

        await host.closeSession(session)
        await eventually { log.events["dev.one#1"] == ["closed:\(session)"] && hookTimers == 1 }
        timer.fire()

        await eventually { log.cancelled("dev.one#1") == 1 }
        #expect(log.cancelledWhileRunning("dev.one#1"))
        #expect(host.health(ModuleID("dev.one")) == .ready)
        await host.deliver(.didReceiveMemoryWarning)
        #expect(log.events["dev.one#1"] == ["closed:\(session)", "memoryWarning"])
    }

    /// Sign-out goes through `stopAll()`: it stops the module, closes no session (it stays open for the next unlock),
    /// and so tells no close.
    @Test(.timeLimit(.minutes(1))) func stopAllTellsNoSessionCloseAndLeavesTheSessionOpen() async throws {
        let (host, workspace) = try await readyHost([.lifecycle(id: "dev.one", log: log)], enabled: ["dev.one"])
        _ = try await openSession("dev.one", in: host)

        let stopping = Task { await host.stopAll() }
        await eventually { log.stopped("dev.one#1") == 1 }
        timer.fire()
        await stopping.value

        #expect(log.events.isEmpty)
        #expect(workspace.sessionStore.openCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func closingAfterStopAllTellsNothing() async throws {
        let (host, _) = try await readyHost([.lifecycle(id: "dev.one", log: log)], enabled: ["dev.one"])
        let session = try await openSession("dev.one", in: host)
        let stopping = Task { await host.stopAll() }
        await eventually { log.stopped("dev.one#1") == 1 }
        timer.fire()
        await stopping.value

        await host.closeSession(session)

        #expect(log.events.isEmpty)
        #expect(hookTimers == 0, "Nothing was queued")
    }

    /// Clear Data removes the module's sessions with no instance running, so neither the stopped instance nor the fresh
    /// one is told: `stop()` already let go of everything, and the fresh one built nothing for that session.
    @Test(.timeLimit(.minutes(1))) func clearDataTellsNoSessionClose() async throws {
        let (host, _) = try await readyHost([.lifecycle(id: "dev.one", log: log)], enabled: ["dev.one"])
        _ = try await openSession("dev.one", in: host)

        try await host.clearData(for: ModuleID("dev.one"))
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        await eventually { log.made("dev.one") == 2 }
        await host.deliver(.didReceiveMemoryWarning)

        #expect(host.recents.isEmpty)
        #expect(log.stopped("dev.one#1") == 1)
        #expect(log.events == ["dev.one#2": ["memoryWarning"]])
    }

    @Test(.timeLimit(.minutes(1))) func closingOneModulesSessionTellsNoOtherModule() async throws {
        let (host, _) = try await readyHost([.lifecycle(id: "dev.alpha", log: log), .lifecycle(id: "dev.beta", log: log)], enabled: ["dev.alpha", "dev.beta"])
        let alpha = try await openSession("dev.alpha", in: host)
        _ = try await openSession("dev.beta", in: host)

        await host.closeSession(alpha)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events["dev.alpha#1"] == ["closed:\(alpha)", "memoryWarning"])
        #expect(log.events["dev.beta#1"] == ["memoryWarning"])
    }

    /// A module that doesn't adopt `ShellModuleLifecycle` is never asked: its session closes as before, nothing is queued.
    @Test(.timeLimit(.minutes(1))) func aModuleWithoutTheHookIsUnaffected() async throws {
        let (host, _) = try await readyHost([.plain(id: "dev.plain")], enabled: ["dev.plain"])
        let session = try await openSession("dev.plain", in: host)

        await host.closeSession(session)

        #expect(host.recents.isEmpty)
        #expect(host.openModule == nil)
        #expect(host.health(ModuleID("dev.plain")) == .ready)
        #expect(hookTimers == 0)
    }

    /// A module adopting the protocol for another hook gets the protocol's no-op for this one.
    @Test(.timeLimit(.minutes(1))) func aModuleAdoptingOtherHooksGetsTheDefault() async throws {
        let (host, _) = try await readyHost([.memoryOnly(id: "dev.memory", log: log)], enabled: ["dev.memory"])
        let session = try await openSession("dev.memory", in: host)

        await host.closeSession(session)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events == ["dev.memory#1": ["memoryWarning"]])
        #expect(host.health(ModuleID("dev.memory")) == .ready)
    }

    /// Recents lists restored sessions of enabled modules whatever their health, so a close can come while a module is
    /// starting or failed. Nothing is told: a starting instance has built no model yet, and a failed one is gone.
    @Test(.timeLimit(.minutes(1))) func aCloseWhileTheModuleIsStartingOrFailedTellsNothing() async throws {
        let starting = Gate()
        let workspace = FakeWorkspace(enabled: ["dev.starting", "dev.failed"])
        let startingSession = try await workspace.sessionStore.openOrReuse(for: ModuleID("dev.starting")).id
        let failedSession = try await workspace.sessionStore.openOrReuse(for: ModuleID("dev.failed")).id
        let host = try host([.lifecycle(id: "dev.starting", log: log, start: .waitFor(starting)), .lifecycle(id: "dev.failed", log: log, start: .fail)])
        await host.start(in: workspace)
        await whenObserved { if case .failed = host.health(ModuleID("dev.failed")) { true } else { false } }
        await whenObserved { host.recents.count == 2 }
        #expect(host.health(ModuleID("dev.starting")) == .starting)

        await host.closeSession(startingSession)
        await host.closeSession(failedSession)
        starting.open()
        await whenObserved { host.health(ModuleID("dev.starting")) == .ready }
        await host.deliver(.didReceiveMemoryWarning)

        #expect(host.recents.isEmpty)
        #expect(log.events == ["dev.starting#1": ["memoryWarning"]])
    }

    /// A close the store refused leaves the session open, so the module is told nothing.
    @Test(.timeLimit(.minutes(1))) func aCloseTheStoreRefusedTellsNothing() async throws {
        let (host, workspace) = try await readyHost([.lifecycle(id: "dev.one", log: log)], enabled: ["dev.one"])
        let session = try await openSession("dev.one", in: host)
        workspace.sessionStore.setFailing(true)

        await host.closeSession(session)
        workspace.sessionStore.setFailing(false)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(host.recents.map(\.id) == [session])
        #expect(log.events["dev.one#1"] == ["memoryWarning"])
    }

    @Test(.timeLimit(.minutes(1))) func closingTheSameSessionTwiceTellsOnce() async throws {
        let (host, _) = try await readyHost([.lifecycle(id: "dev.one", log: log)], enabled: ["dev.one"])
        let session = try await openSession("dev.one", in: host)

        async let first: Void = host.closeSession(session)
        async let second: Void = host.closeSession(session)
        _ = await (first, second)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events["dev.one#1"] == ["closed:\(session)", "memoryWarning"])
    }

    /// Two quick closes of two sessions reach the module in the order they happened.
    @Test(.timeLimit(.minutes(1))) func closeReopenAndCloseAgainTellsEachInOrder() async throws {
        let (host, _) = try await readyHost([.lifecycle(id: "dev.one", log: log)], enabled: ["dev.one"])
        let first = try await openSession("dev.one", in: host)
        await host.closeSession(first)
        let second = try await openSession("dev.one", in: host)

        await host.closeSession(second)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(first != second)
        #expect(log.events["dev.one#1"] == ["closed:\(first)", "closed:\(second)", "memoryWarning"])
    }
}
