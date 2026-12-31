import Foundation
import SwiftUI
import Synchronization
import Testing
import ModuleKit
@testable import ModuleHost

/// How a scripted module's `start()` behaves.
enum StartScript: Sendable {
    case succeed
    case fail
    /// Wait for the gate, then succeed. Honors cancellation.
    case waitFor(Gate)
    /// Wait for the gate even when cancelled, like a module that ignores cancellation.
    case ignoreCancellationUntil(Gate)
    /// Register `Echo`, then succeed.
    case registerEcho
    /// Register `Echo`, then throw.
    case registerEchoThenFail
    /// Register `Echo`, then wait for the gate. Honors cancellation.
    case registerEchoThenWaitFor(Gate)
}

struct ScriptError: Error {}

/// Counts what the host did to each scripted module, across every instance it built, and records every breach of
/// "a module never has two live instances": an instance built while an earlier instance of the same ID has not returned from `stop()`.
final class ModuleLog: Sendable {
    private struct State {
        var made: [String: Int] = [:]
        var stopped: [String: Int] = [:]
        var contexts: [String: ModuleContext] = [:]
        /// Instances built and not yet returned from `stop()`, per module ID.
        var live: [String: Int] = [:]
        var violations: [String] = []
        /// The accounts each module was ever built for.
        var accounts: [String: Set<String>] = [:]
        /// `start()` calls that have not returned yet, per module ID.
        var startsRunning: [String: Int] = [:]
        /// `stop()` calls and lifecycle hooks that have not returned yet, per module ID (ISA-58).
        var stopsRunning: [String: Int] = [:]
        var hooksRunning: [String: Int] = [:]
        var hooks: [String: Int] = [:]
    }

    /// Lifecycle hooks that began, per module ID.
    func hooks(_ id: String) -> Int { state.withLock { $0.hooks[id, default: 0] } }

    /// A hook must never overlap its module's start, stop, or another hook: the lane runs them one at a time.
    fileprivate func recordHookBegan(_ id: String) {
        state.withLock {
            if $0.startsRunning[id, default: 0] + $0.stopsRunning[id, default: 0] + $0.hooksRunning[id, default: 0] > 0 {
                $0.violations.append("\(id): a lifecycle hook began while a start, stop, or hook of it was running")
            }
            $0.hooksRunning[id, default: 0] += 1
            $0.hooks[id, default: 0] += 1
        }
    }

    fileprivate func recordHookEnded(_ id: String) { state.withLock { $0.hooksRunning[id, default: 0] -= 1 } }

    fileprivate func recordStopBegan(_ id: String) {
        state.withLock {
            if $0.hooksRunning[id, default: 0] > 0 { $0.violations.append("\(id): stop() began while a lifecycle hook was running") }
            $0.stopsRunning[id, default: 0] += 1
        }
    }
    private let state = Mutex(State())

    func accounts(_ id: String) -> Set<String> { state.withLock { $0.accounts[id] ?? [] } }

    func made(_ id: String) -> Int { state.withLock { $0.made[id, default: 0] } }
    func stopped(_ id: String) -> Int { state.withLock { $0.stopped[id, default: 0] } }
    /// `stop()` calls that began and have not returned yet.
    func stopsRunning(_ id: String) -> Int { state.withLock { $0.stopsRunning[id, default: 0] } }
    func live(_ id: String) -> Int { state.withLock { $0.live[id, default: 0] } }
    func context(_ id: String) -> ModuleContext? { state.withLock { $0.contexts[id] } }
    /// Keeps the context of a module that isn't scripted, so a test can reach its services; counts nothing.
    func record(_ context: ModuleContext) { state.withLock { $0.contexts[context.moduleID.rawValue] = context } }
    var violations: [String] { state.withLock { $0.violations } }

    fileprivate func recordMade(_ context: ModuleContext) {
        let id = context.moduleID.rawValue
        state.withLock {
            if $0.live[id, default: 0] > 0 { $0.violations.append("\(id): instance \($0.made[id, default: 0] + 1) built while \($0.live[id]!) earlier instance(s) still live") }
            if $0.startsRunning[id, default: 0] > 0 { $0.violations.append("\(id): instance \($0.made[id, default: 0] + 1) built while an earlier start() was still running") }
            $0.made[id, default: 0] += 1
            $0.live[id, default: 0] += 1
            $0.contexts[id] = context
            $0.accounts[id, default: []].insert(context.account.workosUserID)
        }
    }

    fileprivate func recordStartBegan(_ id: String) {
        state.withLock {
            if $0.hooksRunning[id, default: 0] > 0 { $0.violations.append("\(id): start() began while a lifecycle hook was running") }
            $0.startsRunning[id, default: 0] += 1
        }
    }
    fileprivate func recordStartEnded(_ id: String) { state.withLock { $0.startsRunning[id, default: 0] -= 1 } }

    fileprivate func recordStopped(_ id: String) {
        state.withLock {
            // stop() must never overlap the instance's own start(), or the next instance could be built beside it.
            if $0.startsRunning[id, default: 0] > 0 { $0.violations.append("\(id): stop() returned while a start() was still running") }
            $0.stopsRunning[id, default: 0] -= 1
            $0.stopped[id, default: 0] += 1
            $0.live[id, default: 0] -= 1
            if $0.live[id, default: 0] < 0 { $0.violations.append("\(id): stopped more often than built") }
        }
    }
}

final class ScriptedModule: ShellModule {
    private let id: String
    private let script: StartScript
    private let log: ModuleLog
    private let stopGate: Gate?
    private let context: ModuleContext
    private let hookScript: (@Sendable () -> StartScript)?

    init(context: ModuleContext, script: StartScript, log: ModuleLog, stopGate: Gate? = nil, hookScript: (@Sendable () -> StartScript)? = nil) {
        self.context = context
        self.id = context.moduleID.rawValue
        self.script = script
        self.log = log
        self.stopGate = stopGate
        self.hookScript = hookScript
        log.recordMade(context)
    }

    /// Runs one lifecycle hook as `hookScript` says (only the waiting cases matter; anything else returns at once).
    fileprivate func runHook() async {
        log.recordHookBegan(id)
        defer { log.recordHookEnded(id) }
        switch hookScript?() {
        case .waitFor(let gate)?: try? await gate.wait()
        case .ignoreCancellationUntil(let gate)?: await gate.waitIgnoringCancellation()
        default: return
        }
    }

    func start() async throws {
        log.recordStartBegan(id)
        defer { log.recordStartEnded(id) }
        switch script {
        case .succeed: return
        case .fail: throw ScriptError()
        case .waitFor(let gate): try await gate.wait()
        case .ignoreCancellationUntil(let gate): await gate.waitIgnoringCancellation()
        case .registerEcho:
            try await registerEcho()
        case .registerEchoThenFail:
            try await registerEcho()
            throw ScriptError()
        case .registerEchoThenWaitFor(let gate):
            try await registerEcho()
            try await gate.wait()
        }
    }

    private func registerEcho() async throws {
        let id = self.id
        try await context.capabilities.register(Echo.self) { "\(id): \($0)" }
    }

    func stop() async {
        log.recordStopBegan(id)
        // A held stop shows whether the host waits for stop() to return before building the next instance.
        await stopGate?.waitIgnoringCancellation()
        log.recordStopped(id)
    }

    @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(Text(id)) }
}

/// Every scripted module hears lifecycle events, so interleavings can mix them with starts and stops (ISA-58).
extension ScriptedModule: ShellModuleLifecycle {
    func appDidEnterBackground() async { await runHook() }
    func appWillEnterForeground() async { await runHook() }
    func didReceiveMemoryWarning() async { await runHook() }
}

extension ModuleEntry {
    static func scripted(
        id: String,
        name: String,
        storageSchemaVersion: Int = 1,
        enabledByDefault: Bool = true,
        log: ModuleLog = ModuleLog(),
        stopGate: Gate? = nil,
        script: @escaping @Sendable () -> StartScript = { .succeed },
        // After `script`, so existing trailing closures keep binding to `script`.
        makeStopGate: @escaping @Sendable () -> Gate? = { nil },
        hookScript: (@Sendable () -> StartScript)? = nil
    ) -> ModuleEntry {
        let descriptor = ModuleDescriptor(
            id: ModuleID(id), displayName: name, systemImage: "square", releaseVersion: "1.0.0",
            storageSchemaVersion: storageSchemaVersion, enabledByDefault: enabledByDefault
        )
        return ModuleEntry(descriptor: descriptor) { ScriptedModule(context: $0, script: script(), log: log, stopGate: stopGate ?? makeStopGate(), hookScript: hookScript) }
    }
}

/// A one-shot latch that tests open by hand.
final class Gate: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func open() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            defer { s.waiters = [] }
            return s.waiters
        }
        waiters.forEach { $0.resume() }
    }

    func waitIgnoringCancellation() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { s -> Bool in
                if s.open { return true }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// Like `waitIgnoringCancellation`, but polls so a cancelled task throws promptly.
    func wait() async throws {
        while !state.withLock({ $0.open }) {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// Stands in for `Task.sleep` so a test decides when the startup limit runs out.
final class ManualTimer: Sendable {
    private let state = Mutex<(requested: [Duration], waiters: [Int: CheckedContinuation<Void, Error>], next: Int)>(([], [:], 0))

    var requested: [Duration] { state.withLock { $0.requested } }
    /// How many 30 s sleeps were requested: module startup limits and stopAll waits, leaving out the 10 s enabled-list read.
    var limitRequests: Int { requested.filter { $0 == .seconds(30) }.count }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in try await self.wait(duration) }
    }

    /// Ends every sleep that is currently waiting.
    func fire() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Error>] in
            defer { s.waiters = [:] }
            return Array(s.waiters.values)
        }
        waiters.forEach { $0.resume() }
    }

    private func wait(_ duration: Duration) async throws {
        let key = state.withLock { s -> Int in s.requested.append(duration); s.next += 1; return s.next }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = state.withLock { s -> Bool in
                    if Task.isCancelled { return true }
                    s.waiters[key] = continuation
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: key) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

final class FakeWorkspace: ModuleWorkspace {
    let account: AccountContext
    let root: URL
    let sessionStore = MemorySessionStore()
    var sessions: any ModuleSessionStore { sessionStore }
    let inbox = MemoryNotificationInbox()
    var notificationInbox: (any NotificationInbox)? { inbox }
    private let state: Mutex<(enabled: Set<String>?, failingStorage: Set<String>, enabledReads: Int)>

    /// `enabled == nil` makes reading the enabled list fail.
    init(enabled: Set<String>?, failingStorage: Set<String> = [], account: AccountContext = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")) {
        self.account = account
        root = FileManager.default.temporaryDirectory.appendingPathComponent("module-host-tests-\(UUID().uuidString)", isDirectory: true)
        state = Mutex((enabled, failingStorage, 0))
    }

    var enabledReads: Int { state.withLock { $0.enabledReads } }
    func setEnabled(_ enabled: Set<String>?) { state.withLock { $0.enabled = enabled } }

    private let clears = Mutex<(failing: Bool, cleared: [String], onClear: (@Sendable () -> Void)?, gate: Gate?)>((false, [], nil, nil))
    var clearedIDs: [String] { clears.withLock { $0.cleared } }
    func setClearFails(_ failing: Bool) { clears.withLock { $0.failing = failing } }
    /// Runs inside `clearData`, so a test can see what was true at that moment.
    func onClear(_ action: @escaping @Sendable () -> Void) { clears.withLock { $0.onClear = action } }
    /// Holds `clearData` open until the gate opens, after `onClear` ran.
    func holdClears(until gate: Gate) { clears.withLock { $0.gate = gate } }

    func clearData(for descriptor: ModuleDescriptor) async throws {
        let (failing, action, gate) = clears.withLock { ($0.failing, $0.onClear, $0.gate) }
        action?()
        await gate?.waitIgnoringCancellation()
        if failing { throw ScriptError() }
        clears.withLock { $0.cleared.append(descriptor.id.rawValue) }
    }

    private let saves = Mutex<(failing: Bool, count: Int)>((false, 0))
    var enabledSaves: Int { saves.withLock { $0.count } }
    func setSavesFail(_ failing: Bool) { saves.withLock { $0.failing = failing } }

    func setEnabled(_ enabled: Bool, for id: ModuleID) async throws {
        try saves.withLock {
            if $0.failing { throw ScriptError() }
            $0.count += 1
        }
        state.withLock {
            var set = $0.enabled ?? []
            if enabled { set.insert(id.rawValue) } else { set.remove(id.rawValue) }
            $0.enabled = set
        }
    }
    func setFailingStorage(_ ids: Set<String>) { state.withLock { $0.failingStorage = ids } }

    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> {
        let enabled = state.withLock { s -> Set<String>? in s.enabledReads += 1; return s.enabled }
        guard let enabled else { throw ScriptError() }
        return Set(descriptors.map(\.id).filter { enabled.contains($0.rawValue) })
    }

    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL {
        if state.withLock({ $0.failingStorage.contains(descriptor.id.rawValue) }) { throw ScriptError() }
        return root.appendingPathComponent(descriptor.id.rawValue, isDirectory: true)
    }

    private let settings = Mutex<[ModuleID: MemorySettingsStorage]>([:])

    func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage {
        settings.withLock { all in
            if let existing = all[descriptor.id] { return existing }
            let created = MemorySettingsStorage()
            all[descriptor.id] = created
            return created
        }
    }
}

/// Test-only defaults for the small single-purpose workspaces in these tests; `FakeWorkspace` implements them for real.
extension ModuleWorkspace {
    func setEnabled(_ enabled: Bool, for id: ModuleID) async throws {}
    var sessions: any ModuleSessionStore { MemorySessionStore() }
}

/// In-memory stand-in for the shell's `module_sessions` table: at most one open session per module.
final class MemorySessionStore: ModuleSessionStore {
    private struct State {
        var open: [ModuleID: ModuleSessionRecord] = [:]
        var next = 0
        var clock: Int64 = 1_000
        var failing = false
    }
    private let state = Mutex(State())

    func setFailing(_ failing: Bool) { state.withLock { $0.failing = failing } }
    var openCount: Int { state.withLock { $0.open.count } }

    func openSessions() async throws -> [ModuleSessionRecord] {
        try state.withLock {
            if $0.failing { throw ScriptError() }
            return Array($0.open.values)
        }
    }

    func openOrReuse(for moduleID: ModuleID) async throws -> ModuleSessionRecord {
        try state.withLock { s in
            if s.failing { throw ScriptError() }
            s.clock += 1
            if var existing = s.open[moduleID] {
                existing.lastActiveAtMilliseconds = s.clock
                s.open[moduleID] = existing
                return existing
            }
            s.next += 1
            let record = ModuleSessionRecord(id: "session-\(s.next)", moduleID: moduleID, activityTitle: nil, lastActiveAtMilliseconds: s.clock)
            s.open[moduleID] = record
            return record
        }
    }

    func close(_ sessionID: String) async throws {
        try state.withLock { s in
            if s.failing { throw ScriptError() }
            s.open = s.open.filter { $0.value.id != sessionID }
        }
    }

    private let titleWrites = Mutex(0)
    private let titleHold = Mutex<Gate?>(nil)
    var titleWriteCount: Int { titleWrites.withLock { $0 } }
    func storedTitle(for moduleID: ModuleID) -> String? { state.withLock { $0.open[moduleID]?.activityTitle } }
    /// The next title write waits for `gate` before it stores anything.
    func holdNextTitleWrite(until gate: Gate) { titleHold.withLock { $0 = gate } }

    func setActivityTitle(_ title: String?, for sessionID: String) async throws {
        titleWrites.withLock { $0 += 1 }
        let gate = titleHold.withLock { held in
            defer { held = nil }
            return held
        }
        await gate?.waitIgnoringCancellation()
        try state.withLock { s in
            if s.failing { throw ScriptError() }
            for (id, record) in s.open where record.id == sessionID {
                var updated = record
                updated.activityTitle = title
                s.open[id] = updated
            }
        }
    }
}

/// Records what a module asked the shell to do.
@MainActor final class ShellRecorder {
    var badges: [Int?] = []
    var homeRequests = 0
    var interaction: ShellInteraction {
        ShellInteraction(setBadge: { [weak self] in self?.badges.append($0) }, returnHome: { [weak self] in self?.homeRequests += 1 })
    }
}

extension ModuleContext {
    /// A context wired to in-memory services, for testing one module on its own.
    @MainActor static func forTests(
        id: ModuleID,
        root: URL,
        settings: MemorySettingsStorage = MemorySettingsStorage(),
        router: CapabilityRouter = CapabilityRouter(),
        run: ModuleRun? = nil,
        shell: ShellRecorder = ShellRecorder(),
        inbox: MemoryNotificationInbox = MemoryNotificationInbox(),
        system: FakeSystemNotifications = FakeSystemNotifications()
    ) -> ModuleContext {
        let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        let run = run ?? ModuleRun(moduleID: id)
        return ModuleContext(
            moduleID: id,
            account: account,
            storage: ModuleStorage(rootURL: root),
            logger: ModuleLogger(subsystem: "tests", moduleID: id),
            settings: ModuleSettings(storage: settings),
            capabilities: RunCapabilityBus(router: router, run: run),
            shell: shell.interaction,
            notifications: RunNotificationService(run: run, inbox: inbox, workspaceID: account.workspaceID, system: system, onPosted: {}),
            permissions: RunPermissionService(run: run, system: system)
        )
    }
}

/// iOS notifications as a test sets them up: a permission state, what was scheduled, and how often anything prompted.
final class FakeSystemNotifications: SystemNotifications {
    struct Scheduled: Equatable { let requestID: String; let title: String; let body: String; let userInfo: [String: String] }
    private let state: Mutex<(status: PermissionStatus, answer: PermissionStatus, scheduled: [Scheduled], prompts: Int, failSchedule: Bool)>

    /// `answer` is what the user picks if prompted while `status` is not determined.
    init(status: PermissionStatus = .notDetermined, answer: PermissionStatus = .granted) {
        state = Mutex((status, answer, [], 0, false))
    }

    var scheduled: [Scheduled] { state.withLock { $0.scheduled } }
    var prompts: Int { state.withLock { $0.prompts } }
    func setFailSchedule(_ failing: Bool) { state.withLock { $0.failSchedule = failing } }

    func status() async -> PermissionStatus { state.withLock { $0.status } }

    func requestAuthorization() async throws -> PermissionStatus {
        state.withLock { s in
            guard s.status == .notDetermined else { return s.status }
            s.prompts += 1
            s.status = s.answer
            return s.status
        }
    }

    private let heldSchedule = Mutex<Gate?>(nil)
    /// The next `schedule` records its alert, then waits for `gate` before returning.
    func holdNextSchedule(until gate: Gate) { heldSchedule.withLock { $0 = gate } }

    func schedule(requestID: String, title: String, body: String, userInfo: [String: String]) async throws {
        try state.withLock { s in
            if s.failSchedule { throw ScriptError() }
            s.scheduled.append(Scheduled(requestID: requestID, title: title, body: body, userInfo: userInfo))
        }
        let gate = heldSchedule.withLock { held -> Gate? in defer { held = nil }; return held }
        await gate?.waitIgnoringCancellation()
    }

    func removeAll(withPrefix prefix: String) async {
        state.withLock { $0.scheduled.removeAll { $0.requestID.hasPrefix(prefix) } }
    }

    func remove(requestID: String) async {
        state.withLock { $0.scheduled.removeAll { $0.requestID == requestID } }
    }
}

/// An account's Notification Center in memory. `holdNextRead` lets a test hold one read open to reorder refreshes.
final class MemoryNotificationInbox: NotificationInbox {
    private let state = Mutex<(records: [NotificationRecord], next: Int, failing: Bool, heldRead: Gate?, heldReadFails: Bool, heldAdd: Gate?)>(([], 0, false, nil, false, nil))
    /// The next `add` stores its entry, then waits for `gate` before returning.
    func holdNextAdd(until gate: Gate) { state.withLock { $0.heldAdd = gate } }
    var records: [NotificationRecord] { state.withLock { $0.records } }
    func setFailing(_ failing: Bool) { state.withLock { $0.failing = failing } }
    /// The next `snapshot` call takes its snapshot, then waits for `gate` before returning it, or before throwing when
    /// `thenFail` is set, so a test can land a late failure.
    func holdNextRead(until gate: Gate, thenFail: Bool = false) { state.withLock { $0.heldRead = gate; $0.heldReadFails = thenFail } }
    /// True once the held read has taken its snapshot.
    var heldReadStarted: Bool { state.withLock { $0.heldRead == nil } }

    func add(_ notification: ModuleNotification, from moduleID: ModuleID) async throws -> NotificationRecord {
        let (record, gate) = try state.withLock { s in
            if s.failing { throw ScriptError() }
            s.next += 1
            let record = NotificationRecord(id: String(format: "N%04d", s.next), moduleID: moduleID, title: notification.title, body: notification.body, destination: notification.destination, createdAtMilliseconds: Int64(s.next), readAtMilliseconds: nil)
            s.records.append(record)
            defer { s.heldAdd = nil }
            return (record, s.heldAdd)
        }
        await gate?.waitIgnoringCancellation()
        return record
    }

    func snapshot(limit: Int) async throws -> NotificationSnapshot {
        let (snapshot, gate, fails) = try state.withLock { s in
            if s.failing { throw ScriptError() }
            defer {
                s.heldRead = nil
                s.heldReadFails = false
            }
            let snapshot = NotificationSnapshot(entries: Array(s.records.reversed().prefix(limit)), unreadCount: s.records.filter { !$0.isRead }.count)
            return (snapshot, s.heldRead, s.heldRead != nil && s.heldReadFails)
        }
        await gate?.waitIgnoringCancellation()
        if fails { throw ScriptError() }
        return snapshot
    }

    func entry(id: String) async throws -> NotificationRecord? {
        try state.withLock { s in
            if s.failing { throw ScriptError() }
            return s.records.first { $0.id == id }
        }
    }

    func setRead(_ read: Bool, id: String) async throws {
        try state.withLock { s in
            if s.failing { throw ScriptError() }
            guard let index = s.records.firstIndex(where: { $0.id == id }) else { return }
            s.records[index].readAtMilliseconds = read ? 1 : nil
        }
    }
}

/// How long `eventually` keeps polling. Generous on purpose (ISA-47): a full parallel `swift test` run shares one main actor
/// across every host test, so a step that takes microseconds alone can wait seconds for its turn. A passing wait returns
/// as soon as its condition holds, so the bound costs nothing unless something is really broken.
let eventuallyLimit: Duration = .seconds(30)

/// Waits for a condition the host reaches asynchronously, failing after `eventuallyLimit` of wall-clock time or when the
/// test is cancelled. Use it for state that can't be observed (fakes behind a lock); for the host's own observable state,
/// `whenObserved` wakes on the change itself.
@MainActor func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    let deadline = ContinuousClock.now.advanced(by: eventuallyLimit)
    while ContinuousClock.now < deadline, !Task.isCancelled {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    if condition() { return }
    Issue.record("Condition never became true", sourceLocation: sourceLocation)
}

/// A test workspace that counts `storageStarted` reports.
protocol CountsStorageStarted: ModuleWorkspace {
    var startedCount: Int { get }
}

/// Waits until module `id` is ready and `storageStarted` has been reported at least `count` times in all, which means
/// the start has finished. `.ready` alone is not enough: the lane shows ready before it awaits `storageStarted`, which
/// runs off the main actor, so a test that reads the count (or queues the next operation) as soon as the module is ready
/// can come before the start has finished (ISA-80).
@MainActor func settle(_ host: ModuleHost, in workspace: some CountsStorageStarted, _ id: ModuleID, startedCount count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
    await eventually({ host.health(id) == .ready && workspace.startedCount >= count }, sourceLocation: sourceLocation)
}

/// Waits until `condition`, which must read only the host's observable state (`tiles`, `health(_:)`, `openModule`, ...),
/// holds. It re-checks only when that state changes, so it waits on the change itself rather than on a polling interval
/// with a limit. It has no limit of its own: give the test a `.timeLimit`, whose cancellation ends the wait with an issue.
@MainActor func whenObserved(_ condition: @escaping @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    while !condition() {
        guard !Task.isCancelled else {
            Issue.record("Condition never became true before the test was cancelled", sourceLocation: sourceLocation)
            return
        }
        await nextObservedChange(of: condition)
    }
}

/// Returns after the next change to the observable state `condition` reads, at once if the condition already holds, or
/// when the task is cancelled.
@MainActor private func nextObservedChange(of condition: @escaping @MainActor () -> Bool) async {
    let wake = Wake()
    await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            wake.arm(continuation)
            let met = withObservationTracking { condition() } onChange: { wake.fire() }
            if met { wake.fire() }
        }
    } onCancel: {
        wake.fire()
    }
}

/// Resumes one waiter exactly once, whichever of "armed" and "fired" comes first.
private final class Wake: Sendable {
    private let state = Mutex<(continuation: CheckedContinuation<Void, Never>?, fired: Bool)>((nil, false))

    func arm(_ continuation: CheckedContinuation<Void, Never>) {
        let resumeNow = state.withLock { s -> Bool in
            if s.fired { return true }
            s.continuation = continuation
            return false
        }
        if resumeNow { continuation.resume() }
    }

    func fire() {
        let continuation = state.withLock { s -> CheckedContinuation<Void, Never>? in
            s.fired = true
            defer { s.continuation = nil }
            return s.continuation
        }
        continuation?.resume()
    }
}
