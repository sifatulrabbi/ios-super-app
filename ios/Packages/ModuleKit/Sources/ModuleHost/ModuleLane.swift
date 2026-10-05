import Foundation
import Synchronization
import ModuleKit

/// One `ShellModuleLifecycle` call a lane runs: an app event, which `ModuleHost.deliver(_:)` sends to every ready module,
/// or a session close, which `ModuleHost` sends to the one module whose session closed.
enum LaneHook: Sendable, Hashable {
    case app(AppLifecycleEvent)
    case sessionClosed(sessionID: String)

    func deliver(to module: any ShellModuleLifecycle) async {
        switch self {
        case .app(let event): await event.deliver(to: module)
        case .sessionClosed(let sessionID): await module.sessionDidClose(sessionID)
        }
    }
}

/// Every start, stop, and lifecycle hook of one module, run strictly one after another.
@MainActor final class ModuleLane {
    private enum State {
        case idle
        case starting
        case ready(any ShellModule)
        /// Waiting for an abandoned or cancelled start to exit, then for `stop()`. Carries the failure if a timeout caused it.
        case stopping(ModuleFailure?)
    }

    let entry: ModuleEntry
    private let startupLimit: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let loggerSubsystem: String
    private let router: CapabilityRouter
    private let systemNotifications: any SystemNotifications
    private let onChange: @MainActor () -> Void
    private let onReturnHome: @MainActor (ModuleID) -> Void
    private let onActivityTitle: @MainActor (ModuleID, String?) -> Void
    private let onFullScreen: @MainActor (ModuleID, Bool) -> Void
    private let isFullScreen: @MainActor (ModuleID) -> Bool
    private let onNotificationPosted: @MainActor @Sendable () -> Void
    private let onFailure: @MainActor (ModuleID, ModuleFailure, AccountContext) -> Void

    /// The open run: from building the instance until it is closed, right before `stop()`.
    private var run: ModuleRun?
    /// Set by the running instance; cleared when its run closes.
    private(set) var badge: Int?

    private var tail: Task<Void, Never>?
    private var pendingOperations = 0
    private var queuedStarts = 0
    /// Every stop request starts a new generation. A start queued before the latest request never runs; one already
    /// running stops. Starts read the current generation without starting one, so starts never make each other stale.
    private let stopRequests = Generations()
    /// The in-flight start's work and its timer, so a stop request can cancel both at once.
    private var running: (work: Task<Void, Error>, timer: Task<Void, Error>)?
    /// Storage preparation (which may run a data migration) for the start in progress, so a stop request can cancel it.
    private var preparing: Task<URL, Error>?
    /// The lifecycle hook in progress, so a stop request can cancel it instead of waiting out its limit.
    private var hook: Task<Void, Never>?
    private var lastFailure: ModuleFailure?
    private var state: State = .idle

    init(
        entry: ModuleEntry,
        startupLimit: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        loggerSubsystem: String,
        router: CapabilityRouter,
        systemNotifications: any SystemNotifications,
        onChange: @escaping @MainActor () -> Void,
        onReturnHome: @escaping @MainActor (ModuleID) -> Void,
        onActivityTitle: @escaping @MainActor (ModuleID, String?) -> Void,
        onFullScreen: @escaping @MainActor (ModuleID, Bool) -> Void,
        isFullScreen: @escaping @MainActor (ModuleID) -> Bool,
        onNotificationPosted: @escaping @MainActor @Sendable () -> Void,
        onFailure: @escaping @MainActor (ModuleID, ModuleFailure, AccountContext) -> Void
    ) {
        self.entry = entry
        self.startupLimit = startupLimit
        self.sleep = sleep
        self.loggerSubsystem = loggerSubsystem
        self.router = router
        self.systemNotifications = systemNotifications
        self.onChange = onChange
        self.onReturnHome = onReturnHome
        self.onActivityTitle = onActivityTitle
        self.onFullScreen = onFullScreen
        self.isFullScreen = isFullScreen
        self.onNotificationPosted = onNotificationPosted
        self.onFailure = onFailure
    }

    var health: ModuleHealth {
        if case .ready = state { return .ready }
        if queuedStarts > 0 { return .starting }
        switch state {
        case .stopping(let failure?): return .stopping(failure)
        case .idle: if let lastFailure { return .failed(lastFailure) }
        default: break
        }
        return .starting
    }

    var readyInstance: (any ShellModule)? {
        if case .ready(let module) = state { return module }
        return nil
    }

    /// True only when the last start failed and nothing else is queued, which is exactly when Home shows Retry.
    var canRetry: Bool {
        if case .failed = health, pendingOperations == 0 { return true }
        return false
    }

    func enqueueStart(in workspace: any ModuleWorkspace) {
        let sinceStop = stopRequests.current
        queuedStarts += 1
        enqueue { lane in
            lane.queuedStarts -= 1
            guard sinceStop.isCurrent else { return }
            // An instance that is already running is kept, so no caller can ever start a second one beside it.
            if case .ready = lane.state { return }
            await lane.runStart(in: workspace, sinceStop: sinceStop)
        }
        onChange()
    }

    /// Cancels the running start at once, skips any start queued before now, and queues a stop of a ready instance.
    @discardableResult
    func requestStop() -> Task<Void, Never> {
        _ = stopRequests.next()
        running?.work.cancel()
        running?.timer.cancel()
        preparing?.cancel()
        hook?.cancel()
        return enqueue { lane in await lane.runStop() }
    }

    /// Queues `hook` for the instance that is ready now, if it adopts `ShellModuleLifecycle`. Returns nil when there is
    /// nothing to tell. When its turn comes, it runs only if no stop was asked for since it was queued (like a queued
    /// start, so a hook still waiting never reaches an instance that is being stopped) and that same instance is still
    /// the ready one (a restart queued ahead of it means the instance it was meant for is gone).
    func enqueueLifecycle(_ hook: LaneHook, limit: Duration) -> Task<Void, Never>? {
        guard case .ready(let module) = state, let hooks = module as? any ShellModuleLifecycle else { return nil }
        let sinceStop = stopRequests.current
        return enqueue { lane in
            // A cancelled delivery (its caller gave up) is dropped too.
            guard !Task.isCancelled, sinceStop.isCurrent, case .ready(let current) = lane.state, current === module else { return }
            await lane.runHook(hook, on: hooks, limit: limit)
        }
    }

    /// Runs the hook off the main actor and cancels it at `limit`, then waits for it to return with no limit, like a
    /// timed-out start: the lane's next operation (a stop, say) must never begin while the hook still runs.
    private func runHook(_ hook: LaneHook, on module: any ShellModuleLifecycle, limit: Duration) async {
        let work = Task.detached { await hook.deliver(to: module) }
        let sleep = sleep
        let timer = Task.detached { try await sleep(limit) }
        Task.detached {
            await work.value
            timer.cancel()
        }
        self.hook = work
        // Ends early when the hook returns or the delivery is cancelled; runs out only when the hook took too long.
        _ = await withTaskCancellationHandler {
            try? await timer.value
        } onCancel: {
            timer.cancel()
        }
        work.cancel()
        await work.value
        self.hook = nil
    }

    /// Returns once everything queued so far has run. Operations queued later aren't waited for.
    func settled() async { await tail?.value }

    /// Queues `operation` behind everything already in the lane; every operation queued later waits for it.
    @discardableResult
    func enqueue(_ operation: @escaping @MainActor (ModuleLane) async -> Void) -> Task<Void, Never> {
        let previous = tail
        pendingOperations += 1
        let task = Task { @MainActor in
            await previous?.value
            await operation(self)
            self.pendingOperations -= 1
            self.onChange()
        }
        tail = task
        return task
    }

    /// The account the current start runs in, and whether its failure was already reported. A failure is reported as
    /// soon as it appears, which for a timeout is `.stopping(failure)`: a module that never returns from a cancelled start
    /// would otherwise never be reported (ISA-28 review).
    private var startAccount: AccountContext?
    private var failureReported = false

    private func set(_ newState: State, failure: ModuleFailure? = nil) {
        lastFailure = failure
        state = newState
        onChange()
        var appeared = failure
        if case .stopping(let stopping?) = newState { appeared = stopping }
        if let appeared, !failureReported, let startAccount {
            failureReported = true
            onFailure(entry.descriptor.id, appeared, startAccount)
        }
    }

    private func runStart(in workspace: any ModuleWorkspace, sinceStop: Generation) async {
        startAccount = workspace.account
        failureReported = false
        set(.starting)
        let descriptor = entry.descriptor
        let root: URL
        do {
            // A data migration may run here. It has no time limit, but a stop request cancels it between its steps.
            let migration = entry.storageMigration
            let preparation = Task { try await workspace.prepareStorage(for: descriptor, migration: migration) }
            preparing = preparation
            defer { preparing = nil }
            root = try await preparation.value
        } catch {
            set(.idle, failure: error as? ModuleFailure ?? ModuleFailure(.storageUnavailable, message: String(describing: type(of: error))))
            return
        }
        guard sinceStop.isCurrent else {
            set(.idle)
            return
        }

        let run = ModuleRun(moduleID: descriptor.id)
        self.run = run
        let module = entry.make(ModuleContext(
            moduleID: descriptor.id,
            account: workspace.account,
            storage: ModuleStorage(rootURL: root),
            logger: ModuleLogger(subsystem: loggerSubsystem, moduleID: descriptor.id),
            settings: ModuleSettings(storage: workspace.settingsStorage(for: descriptor)),
            capabilities: RunCapabilityBus(router: router, run: run),
            shell: ShellInteraction(
                setBadge: { [weak self] count in
                    guard let self, !run.isClosed else { return }
                    self.badge = count.flatMap { $0 > 0 ? $0 : nil }
                    self.onChange()
                },
                returnHome: { [weak self] in
                    guard let self, !run.isClosed else { return }
                    self.onReturnHome(descriptor.id)
                },
                setActivityTitle: { [weak self] title in
                    guard let self, !run.isClosed else { return }
                    self.onActivityTitle(descriptor.id, title)
                },
                requestFullScreen: { [weak self] on in
                    guard let self, !run.isClosed else { return }
                    self.onFullScreen(descriptor.id, on)
                },
                isFullScreen: { [weak self] in
                    guard let self, !run.isClosed else { return false }
                    return self.isFullScreen(descriptor.id)
                }
            ),
            notifications: RunNotificationService(run: run, inbox: workspace.notificationInbox, workspaceID: workspace.account.workspaceID, system: systemNotifications, onPosted: onNotificationPosted),
            permissions: RunPermissionService(run: run, system: systemNotifications)
        ))
        let work = Task.detached { try await module.start() }
        let sleep = sleep
        let limit = startupLimit
        let timer = Task.detached { try await sleep(limit) }
        let workFinished = Mutex(false)
        Task.detached {
            _ = await work.result
            workFinished.withLock { $0 = true }
            timer.cancel()
        }
        running = (work, timer)
        // The timer ends early when the start finishes or a stop is requested, and runs out only on a timeout.
        // A start that finished as the timer ran out counts as finished, not as a timeout.
        let timedOut = (try? await timer.value) != nil && !workFinished.withLock { $0 }
        running = nil

        let stopRequested = !sinceStop.isCurrent
        if timedOut || stopRequested {
            let failure = stopRequested ? nil : ModuleFailure(.startupTimeout, message: "Start took longer than \(limit)")
            work.cancel()
            // A timed-out or stopped run loses its capabilities at once, even before its work exits.
            await close(run)
            set(.stopping(failure))
            // No time limit here on purpose: the next operation must not begin while this start is still running.
            _ = await work.result
            await module.stop()
            set(.idle, failure: failure)
            return
        }
        switch await work.result {
        case .success:
            // Ready is published before `storageStarted` on purpose, so a slow removal of a migration's old copy never
            // holds Home back. `readyShowsBeforeStorageStartedReturns` pins this order.
            set(.ready(module))
            // Only now may a migration's old copy go: the module has really started on the migrated data.
            await workspace.storageStarted(for: descriptor)
        case .failure(let error):
            let failure = Self.failure(for: error)
            await close(run)
            // Like a timeout: Home shows the failure while stop() runs, and Retry waits until it returns.
            set(.stopping(failure))
            await module.stop()
            set(.idle, failure: failure)
        }
    }

    private func runStop() async {
        guard case .ready(let module) = state else { return }
        if let run { await close(run) }
        set(.stopping(nil))
        await module.stop()
        set(.idle)
    }

    /// Ends a run: its capabilities, badge, and shell calls stop counting. Always before `stop()`, inside the lane.
    private func close(_ run: ModuleRun) async {
        await router.close(run)
        if self.run === run { self.run = nil }
        badge = nil
    }

    /// Names a failed start by its cause. A module's own error contributes only its type to the message, never its contents,
    /// which may hold module data; shell errors (settings versions, capability IDs) are named in full.
    private static func failure(for error: any Error) -> ModuleFailure {
        switch error {
        case CapabilityError.conflict(let id): return ModuleFailure(.capabilityConflict, message: "Another module already provides \(id)")
        case ModuleSettingsError.migrationFailed: return ModuleFailure(.settingsMigrationFailed, message: String(describing: error))
        case is ModuleSettingsError: return ModuleFailure(.settingsUnavailable, message: String(describing: error))
        default: return ModuleFailure(.startupFailed, message: String(describing: type(of: error)))
        }
    }
}
