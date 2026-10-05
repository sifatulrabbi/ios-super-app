import Foundation
import SwiftUI
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// ISA-58: the host tells ready modules that the app went to the background, came back, or got a memory warning. Each
/// event runs in the module's lane, so it never overlaps that module's start or stop, and a slow hook holds back nothing
/// but its own module.
@MainActor struct ModuleHostLifecycleTests {
    let timer = ManualTimer()
    let log = LifecycleLog()
    /// Distinct from the 30 s startup limit and the 10 s state-read limit, so the tests can count these sleeps alone.
    static let hookLimit: Duration = .seconds(5)

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), lifecycleLimit: Self.hookLimit, sleep: timer.sleep)
    }

    private var hookTimers: Int { timer.requested.filter { $0 == Self.hookLimit }.count }

    @Test(.timeLimit(.minutes(1))) func onlyReadyModulesHearAnEvent() async throws {
        let starting = Gate()
        let stopping = Gate()
        let host = try host([
            .lifecycle(id: "dev.ready", log: log),
            .lifecycle(id: "dev.failed", log: log, start: .fail),
            .lifecycle(id: "dev.starting", log: log, start: .waitFor(starting)),
            .lifecycle(id: "dev.stopping", log: log, start: .fail, stopGate: stopping),
            .lifecycle(id: "dev.disabled", log: log),
            // Ready, but doesn't adopt the protocol: skipped without any trouble.
            .plain(id: "dev.plain"),
        ])
        await host.start(in: FakeWorkspace(enabled: ["dev.ready", "dev.failed", "dev.starting", "dev.stopping", "dev.plain"]))
        await whenObserved { host.health(ModuleID("dev.ready")) == .ready && host.health(ModuleID("dev.plain")) == .ready }
        await whenObserved { if case .failed = host.health(ModuleID("dev.failed")) { true } else { false } }
        await whenObserved { if case .stopping = host.health(ModuleID("dev.stopping")) { true } else { false } }
        #expect(host.health(ModuleID("dev.starting")) == .starting)

        await host.deliver(.didEnterBackground)

        #expect(log.events == ["dev.ready#1": ["background"]])
        starting.open()
        stopping.open()
        #expect(log.violations.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func eachEventReachesItsOwnHookInOrder() async throws {
        let host = try host([.lifecycle(id: "dev.one", log: log)])
        await host.start(in: FakeWorkspace(enabled: ["dev.one"]))
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }

        await host.deliver(.didEnterBackground)
        await host.deliver(.willEnterForeground)
        await host.deliver(.didReceiveMemoryWarning)
        // Back to back, as iOS can send them: each still arrives, once.
        await host.deliver(.didEnterBackground)
        await host.deliver(.didEnterBackground)

        #expect(log.events["dev.one#1"] == ["background", "foreground", "memoryWarning", "background", "background"])
    }

    /// A module adopting the protocol for one hook gets the protocol's no-op for the others.
    @Test(.timeLimit(.minutes(1))) func aModuleImplementingOneHookIgnoresTheOthers() async throws {
        let host = try host([.memoryOnly(id: "dev.memory", log: log)])
        await host.start(in: FakeWorkspace(enabled: ["dev.memory"]))
        await whenObserved { host.health(ModuleID("dev.memory")) == .ready }

        await host.deliver(.didEnterBackground)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events == ["dev.memory#1": ["memoryWarning"]])
    }

    /// With no module to tell, the call returns at once and starts no timer.
    @Test(.timeLimit(.minutes(1))) func nothingToDeliverReturnsAtOnce() async throws {
        let host = try host([.plain(id: "dev.plain")])
        await host.deliver(.didEnterBackground)
        await host.start(in: FakeWorkspace(enabled: ["dev.plain"]))
        await whenObserved { host.health(ModuleID("dev.plain")) == .ready }

        await host.deliver(.willEnterForeground)

        #expect(hookTimers == 0)
    }

    /// A hook that never returns, even when cancelled, holds back neither the other modules nor the host: the call
    /// returns at the limit, and the host keeps working.
    @Test(.timeLimit(.minutes(1))) func aHangingHookHoldsBackNeitherOtherModulesNorTheHost() async throws {
        let hang = Gate()
        let host = try host([
            .lifecycle(id: "dev.hung", log: log) { _, _ in .ignoreCancellationUntil(hang) },
            .lifecycle(id: "dev.fine", log: log),
        ])
        await host.start(in: FakeWorkspace(enabled: ["dev.hung", "dev.fine"]))
        await whenObserved { host.health(ModuleID("dev.hung")) == .ready && host.health(ModuleID("dev.fine")) == .ready }

        let delivering = Task { await host.deliver(.didEnterBackground) }
        await eventually { log.events["dev.fine#1"] == ["background"] }
        // One limit per hook, and one for the whole call.
        await eventually { hookTimers == 3 }
        timer.fire()
        await delivering.value

        #expect(log.events["dev.hung#1"] == ["background"])
        #expect(log.finished("dev.hung#1") == 0, "Still running")
        // The host still answers, and the other module still hears the next event. The hung module's copy waits in its
        // own lane, so this call too returns at the limit.
        let next = Task { await host.deliver(.willEnterForeground) }
        await eventually { log.events["dev.fine#1"] == ["background", "foreground"] }
        await eventually { hookTimers == 5 }
        timer.fire()
        await next.value
        #expect(log.events["dev.hung#1"] == ["background"], "The next event waits for the hung hook")

        // That call gave up at its limit, so its event, still waiting, is dropped: it never runs after the hook returns.
        hang.open()
        await eventually { log.finished("dev.hung#1") == 1 }
        await host.deliver(.didReceiveMemoryWarning)
        #expect(log.events["dev.hung#1"] == ["background", "memoryWarning"])
        #expect(log.violations.isEmpty)
    }

    /// A background hook queued behind a slow memory-warning hook is still waiting when `deliver`'s limit runs out. By
    /// then the app's background task may have ended, so it must never start late.
    @Test(.timeLimit(.minutes(1))) func aHookStillWaitingWhenTheLimitRunsOutNeverRuns() async throws {
        let slow = Gate()
        let host = try host([.lifecycle(id: "dev.one", log: log) { event, _ in event == "memoryWarning" ? .ignoreCancellationUntil(slow) : .returns }])
        await host.start(in: FakeWorkspace(enabled: ["dev.one"]))
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        Task { await host.deliver(.didReceiveMemoryWarning) }
        await eventually { log.events["dev.one#1"] == ["memoryWarning"] }

        let background = Task { await host.deliver(.didEnterBackground) }
        // The memory hook's limit, its call's limit, and this call's limit.
        await eventually { hookTimers == 3 }
        timer.fire()
        await background.value
        slow.open()
        await eventually { log.finished("dev.one#1") == 1 }
        await host.deliver(.willEnterForeground)

        #expect(log.events["dev.one#1"] == ["memoryWarning", "foreground"], "The background hook never ran")
        #expect(log.violations.isEmpty)
    }

    /// At the limit the hook is cancelled; one that honors it ends there, and its module keeps running.
    @Test(.timeLimit(.minutes(1))) func aHookPastTheLimitIsCancelled() async throws {
        let never = Gate()
        let host = try host([.lifecycle(id: "dev.slow", log: log) { event, _ in event == "background" ? .waitFor(never) : .returns }])
        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))
        await whenObserved { host.health(ModuleID("dev.slow")) == .ready }

        let delivering = Task { await host.deliver(.didEnterBackground) }
        await eventually { hookTimers == 2 }
        timer.fire()
        await delivering.value

        await eventually { log.cancelled("dev.slow#1") == 1 }
        #expect(host.health(ModuleID("dev.slow")) == .ready)
        await host.deliver(.willEnterForeground)
        #expect(log.events["dev.slow#1"] == ["background", "foreground"])
    }

    /// A stop asked for while a hook runs waits for the hook to return, and cancels it so it can end early.
    @Test(.timeLimit(.minutes(1))) func aStopWaitsForTheRunningHookAndCancelsIt() async throws {
        let held = Gate()
        let host = try host([.lifecycle(id: "dev.one", log: log) { _, _ in .ignoreCancellationUntil(held) }])
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        await host.start(in: workspace)
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        Task { await host.deliver(.didEnterBackground) }
        await eventually { log.events["dev.one#1"] == ["background"] }

        try await host.setEnabled(false, for: ModuleID("dev.one"))
        await eventually { log.cancelledWhileRunning("dev.one#1") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(log.stopped("dev.one#1") == 0, "stop() waits for the hook")

        held.open()
        await eventually { log.stopped("dev.one#1") == 1 }
        #expect(log.violations.isEmpty)
    }

    /// A stop that cancels a hook which honors cancellation doesn't wait out the limit.
    @Test(.timeLimit(.minutes(1))) func aStopEndsAHookThatHonorsCancellationAtOnce() async throws {
        let never = Gate()
        let host = try host([.lifecycle(id: "dev.one", log: log) { _, _ in .waitFor(never) }])
        await host.start(in: FakeWorkspace(enabled: ["dev.one"]))
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        Task { await host.deliver(.didEnterBackground) }
        await eventually { log.events["dev.one#1"] == ["background"] }

        try await host.setEnabled(false, for: ModuleID("dev.one"))

        await eventually { log.stopped("dev.one#1") == 1 }
        #expect(log.cancelled("dev.one#1") == 1)
        #expect(log.violations.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func nothingIsDeliveredAfterTheModulesStopped() async throws {
        let host = try host([.lifecycle(id: "dev.one", log: log)])
        await host.start(in: FakeWorkspace(enabled: ["dev.one"]))
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        let stopping = Task { await host.stopAll() }
        await eventually { log.stopped("dev.one#1") == 1 }
        timer.fire()
        await stopping.value

        await host.deliver(.didEnterBackground)

        #expect(log.events.isEmpty)
    }

    /// An event asked for while the module was ready, but queued behind a stop (here Clear Data's), never reaches the
    /// stopped instance nor the fresh one that replaces it: the lane checks again when the event's turn comes.
    @Test(.timeLimit(.minutes(1))) func anEventQueuedBehindAStopReachesNeitherInstance() async throws {
        let held = Gate()
        let host = try host([.lifecycle(id: "dev.one", log: log) { _, instance in instance == 1 ? .ignoreCancellationUntil(held) : .returns }])
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        await host.start(in: workspace)
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        Task { await host.deliver(.didEnterBackground) }
        await eventually { log.events["dev.one#1"] == ["background"] }

        let clearing = Task { try await host.clearData(for: ModuleID("dev.one")) }
        await eventually { log.cancelledWhileRunning("dev.one#1") }
        // Still ready: the stop is queued behind the held hook.
        #expect(host.health(ModuleID("dev.one")) == .ready)
        let late = Task { await host.deliver(.willEnterForeground) }
        held.open()
        try await clearing.value
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        await eventually { log.made("dev.one") == 2 }
        await late.value
        // Drains the lane: a later event reaches the new instance, so everything queued before it has run.
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events["dev.one#1"] == ["background"])
        #expect(log.events["dev.one#2"] == ["memoryWarning"])
        #expect(log.violations.isEmpty)
    }

    /// When the caller gives up (the app's background time ran out), a hook it queued that is still waiting in its lane
    /// never runs, and `deliver` returns at once.
    @Test(.timeLimit(.minutes(1))) func cancellingTheCallerDropsItsWaitingHooks() async throws {
        let held = Gate()
        let host = try host([
            .lifecycle(id: "dev.busy", log: log) { event, _ in event == "background" ? .ignoreCancellationUntil(held) : .returns },
            .lifecycle(id: "dev.free", log: log),
        ])
        await host.start(in: FakeWorkspace(enabled: ["dev.busy", "dev.free"]))
        await whenObserved { host.health(ModuleID("dev.busy")) == .ready && host.health(ModuleID("dev.free")) == .ready }
        // Occupies dev.busy's lane, so the next event for it waits there.
        Task { await host.deliver(.didEnterBackground) }
        await eventually { log.events["dev.busy#1"] == ["background"] }
        let next = Task { await host.deliver(.willEnterForeground) }
        await eventually { log.events["dev.free#1"] == ["background", "foreground"] }

        next.cancel()
        await next.value
        held.open()
        await eventually { log.finished("dev.busy#1") == 1 }
        // Everything queued before this has run once it arrives.
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events["dev.busy#1"] == ["background", "memoryWarning"], "The cancelled foreground never ran")
        #expect(log.violations.isEmpty)
    }

    /// A running hook that honors cancellation ends when its caller is cancelled, without waiting out the limit.
    @Test(.timeLimit(.minutes(1))) func cancellingTheCallerEndsARunningHook() async throws {
        let never = Gate()
        let host = try host([.lifecycle(id: "dev.slow", log: log) { _, _ in .waitFor(never) }])
        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))
        await whenObserved { host.health(ModuleID("dev.slow")) == .ready }
        let delivering = Task { await host.deliver(.didEnterBackground) }
        await eventually { log.events["dev.slow#1"] == ["background"] }

        delivering.cancel()
        await delivering.value

        await eventually { log.cancelled("dev.slow#1") == 1 }
        #expect(host.health(ModuleID("dev.slow")) == .ready)
    }

    /// Found in review: an event queued while a hook ran, then overtaken by a stop request, used to run on the stopping
    /// instance (it was still ahead of the stop in the lane). A stop request now drops every event that hasn't run yet.
    @Test(.timeLimit(.minutes(1))) func anEventWaitingInTheLaneIsDroppedByALaterStopRequest() async throws {
        let held = Gate()
        let host = try host([.lifecycle(id: "dev.one", log: log) { event, _ in event == "background" ? .ignoreCancellationUntil(held) : .returns }])
        await host.start(in: FakeWorkspace(enabled: ["dev.one"]))
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        Task { await host.deliver(.didEnterBackground) }
        await eventually { log.events["dev.one#1"] == ["background"] }
        let waiting = Task { await host.deliver(.willEnterForeground) }

        try await host.setEnabled(false, for: ModuleID("dev.one"))
        held.open()
        await eventually { log.stopped("dev.one#1") == 1 }
        await waiting.value

        #expect(log.events["dev.one#1"] == ["background"])
        #expect(log.violations.isEmpty)
    }

    /// Turned off and on again while a hook runs: an event asked for then is queued behind the stop and the new start, so
    /// when its turn comes a ready instance is there, but not the one the event was meant for. It is skipped.
    @Test(.timeLimit(.minutes(1))) func anEventQueuedBehindARestartSkipsTheNewInstance() async throws {
        let held = Gate()
        let host = try host([.lifecycle(id: "dev.one", log: log) { _, instance in instance == 1 ? .ignoreCancellationUntil(held) : .returns }])
        await host.start(in: FakeWorkspace(enabled: ["dev.one"]))
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        Task { await host.deliver(.didEnterBackground) }
        await eventually { log.events["dev.one#1"] == ["background"] }

        try await host.setEnabled(false, for: ModuleID("dev.one"))
        try await host.setEnabled(true, for: ModuleID("dev.one"))
        let late = Task { await host.deliver(.willEnterForeground) }
        held.open()
        await late.value
        await eventually { log.made("dev.one") == 2 }
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        await host.deliver(.didReceiveMemoryWarning)

        #expect(log.events["dev.one#1"] == ["background"])
        #expect(log.events["dev.one#2"] == ["memoryWarning"], "The foreground was for instance 1")
        #expect(log.violations.isEmpty)
    }
}

// MARK: Support

/// What each lifecycle module instance heard, keyed `<id>#<instance>`, and every overlap of a hook with a start or stop
/// of the same module.
final class LifecycleLog: Sendable {
    private struct State {
        var made: [String: Int] = [:]
        var events: [String: [String]] = [:]
        var finished: [String: Int] = [:]
        var cancelled: [String: Int] = [:]
        var stopped: [String: Int] = [:]
        /// Hooks, starts, and stops running now, per module ID.
        var busy: [String: Int] = [:]
        var violations: [String] = []
    }
    private let state = Mutex(State())

    var events: [String: [String]] { state.withLock { $0.events } }
    var violations: [String] { state.withLock { $0.violations } }
    func made(_ id: String) -> Int { state.withLock { $0.made[id, default: 0] } }
    func finished(_ key: String) -> Int { state.withLock { $0.finished[key, default: 0] } }
    func cancelled(_ key: String) -> Int { state.withLock { $0.cancelled[key, default: 0] } }
    func stopped(_ key: String) -> Int { state.withLock { $0.stopped[key, default: 0] } }

    /// Set once a running hook of this instance has seen its task cancelled.
    private let cancelSeen = Mutex<Set<String>>([])
    func cancelledWhileRunning(_ key: String) -> Bool { cancelSeen.withLock { $0.contains(key) } }
    fileprivate func sawCancellation(_ key: String) { _ = cancelSeen.withLock { $0.insert(key) } }

    fileprivate func make(_ id: String) -> Int { state.withLock { $0.made[id, default: 0] += 1; return $0.made[id]! } }

    fileprivate func began(_ what: String, id: String, key: String, event: String? = nil) {
        state.withLock {
            if $0.busy[id, default: 0] > 0 { $0.violations.append("\(key): \(what) began while another call of \(id) was running") }
            $0.busy[id, default: 0] += 1
            if let event { $0.events[key, default: []].append(event) }
        }
    }

    fileprivate func ended(id: String, key: String, hook: Bool = false, cancelled: Bool = false, stop: Bool = false) {
        state.withLock {
            $0.busy[id, default: 0] -= 1
            if hook, cancelled { $0.cancelled[key, default: 0] += 1 }
            if hook, !cancelled { $0.finished[key, default: 0] += 1 }
            if stop { $0.stopped[key, default: 0] += 1 }
        }
    }
}

enum LifecycleStart: Sendable {
    case succeed
    case fail
    case waitFor(Gate)
}

enum LifecycleHook: Sendable {
    case returns
    /// Waits for the gate; a cancellation ends it early.
    case waitFor(Gate)
    /// Waits for the gate even when cancelled.
    case ignoreCancellationUntil(Gate)
}

final class LifecycleModule: ShellModule, ShellModuleLifecycle {
    private let id: String
    private let key: String
    private let instance: Int
    private let log: LifecycleLog
    private let startScript: LifecycleStart
    private let stopGate: Gate?
    private let hook: @Sendable (String, Int) -> LifecycleHook

    init(context: ModuleContext, log: LifecycleLog, start: LifecycleStart, stopGate: Gate?, hook: @escaping @Sendable (String, Int) -> LifecycleHook) {
        id = context.moduleID.rawValue
        instance = log.make(id)
        key = "\(id)#\(instance)"
        self.log = log
        startScript = start
        self.stopGate = stopGate
        self.hook = hook
    }

    func start() async throws {
        log.began("start", id: id, key: key)
        defer { log.ended(id: id, key: key) }
        switch startScript {
        case .succeed: return
        case .fail: throw ScriptError()
        case .waitFor(let gate): try await gate.wait()
        }
    }

    func stop() async {
        log.began("stop", id: id, key: key)
        await stopGate?.waitIgnoringCancellation()
        log.ended(id: id, key: key, stop: true)
    }

    func appDidEnterBackground() async { await run("background") }
    func appWillEnterForeground() async { await run("foreground") }
    func didReceiveMemoryWarning() async { await run("memoryWarning") }
    func sessionDidClose(_ sessionID: String) async { await run("closed:\(sessionID)") }

    private func run(_ event: String) async {
        log.began("hook", id: id, key: key, event: event)
        var cancelled = false
        switch hook(event, instance) {
        case .returns:
            break
        case .waitFor(let gate):
            do { try await gate.wait() } catch {
                log.sawCancellation(key)
                cancelled = true
            }
        case .ignoreCancellationUntil(let gate):
            let key = key, log = log
            await withTaskCancellationHandler {
                await gate.waitIgnoringCancellation()
            } onCancel: {
                log.sawCancellation(key)
            }
        }
        log.ended(id: id, key: key, hook: true, cancelled: cancelled)
    }

    @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(Text(id)) }
}

/// Adopts the protocol for the memory warning only.
final class MemoryOnlyModule: ShellModule, ShellModuleLifecycle {
    private let key: String
    private let log: LifecycleLog

    init(context: ModuleContext, log: LifecycleLog) {
        let id = context.moduleID.rawValue
        key = "\(id)#\(log.make(id))"
        self.log = log
    }

    func start() async throws {}
    func stop() async {}
    func didReceiveMemoryWarning() async {
        log.began("hook", id: key, key: key, event: "memoryWarning")
        log.ended(id: key, key: key, hook: true)
    }
    @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(EmptyView()) }
}

/// Doesn't adopt `ShellModuleLifecycle`.
final class PlainModule: ShellModule {
    func start() async throws {}
    func stop() async {}
    @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(EmptyView()) }
}

extension ModuleEntry {
    static func plain(id: String) -> ModuleEntry {
        ModuleEntry(descriptor: descriptor(id)) { _ in PlainModule() }
    }

    static func lifecycle(
        id: String,
        log: LifecycleLog,
        start: LifecycleStart = .succeed,
        stopGate: Gate? = nil,
        hook: @escaping @Sendable (_ event: String, _ instance: Int) -> LifecycleHook = { _, _ in .returns }
    ) -> ModuleEntry {
        ModuleEntry(descriptor: descriptor(id)) { LifecycleModule(context: $0, log: log, start: start, stopGate: stopGate, hook: hook) }
    }

    static func memoryOnly(id: String, log: LifecycleLog) -> ModuleEntry {
        ModuleEntry(descriptor: descriptor(id)) { MemoryOnlyModule(context: $0, log: log) }
    }

    private static func descriptor(_ id: String) -> ModuleDescriptor {
        ModuleDescriptor(id: ModuleID(id), displayName: id, systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
    }
}
