import Foundation
import Observation
import Synchronization
import ModuleKit

/// Why a module is not running. Two failures are equal when their codes match; the message is diagnostic text that never holds module data.
public struct ModuleFailure: Error, Hashable, Sendable {
    public enum Code: String, Sendable {
        case startupTimeout = "startup_timeout"
        case startupFailed = "startup_failed"
        case storageUnavailable = "storage_unavailable"
        /// The module's data is in a form this build can't use (newer, too old, or ambiguous). Nothing was deleted.
        case storageUnsupported = "storage_unsupported"
        /// Migrating the module's data failed; its previous data is untouched.
        case storageMigrationFailed = "storage_migration_failed"
        case stateUnavailable = "state_unavailable"
        case capabilityConflict = "capability_conflict"
        /// The module's saved settings could not be read: they come from a newer build or don't decode. Nothing was changed.
        case settingsUnavailable = "settings_unavailable"
        /// Migrating the module's saved settings to its current version failed; they are untouched.
        case settingsMigrationFailed = "settings_migration_failed"
    }

    public let code: Code
    public let message: String

    public init(_ code: Code, message: String = "") {
        self.code = code
        self.message = message
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.code == rhs.code }
    public func hash(into hasher: inout Hasher) { hasher.combine(code) }
}

public enum ModuleHealth: Hashable, Sendable {
    case starting
    case ready
    /// The start failed or timed out, and the host is waiting for the abandoned work to exit before Retry is allowed.
    case stopping(ModuleFailure)
    case failed(ModuleFailure)
}

public struct ModuleTile: Identifiable, Hashable, Sendable {
    public let descriptor: ModuleDescriptor
    public let health: ModuleHealth
    /// Set by the module through `ShellInteraction.setBadge`; nil means no badge.
    public let badge: Int?
    public var id: ModuleID { descriptor.id }

    public init(descriptor: ModuleDescriptor, health: ModuleHealth, badge: Int?) {
        self.descriptor = descriptor
        self.health = health
        self.badge = badge
    }
}

/// What the app tells running modules through `ModuleHost.deliver(_:)`; each case calls the `ShellModuleLifecycle` hook
/// of the same name.
public enum AppLifecycleEvent: Sendable, Hashable {
    case didEnterBackground
    case willEnterForeground
    case didReceiveMemoryWarning

    func deliver(to module: any ShellModuleLifecycle) async {
        switch self {
        case .didEnterBackground: await module.appDidEnterBackground()
        case .willEnterForeground: await module.appWillEnterForeground()
        case .didReceiveMemoryWarning: await module.didReceiveMemoryWarning()
        }
    }
}

/// Starts the enabled modules of one unlocked workspace and tracks each one's health.
///
/// Each module has one lane that runs every start and stop for that module strictly in order, and an operation begins only
/// after the previous one has returned, including the module's own `start()` and `stop()`. So a module never has two live
/// instances, whatever order starts, stops, retries, and timeouts arrive in. Lanes run independently, so one slow or failing
/// module never holds back another module or Home. Workspace-level calls (`start(in:)`, `reload()`, `stopAll()`) run in order too.
@MainActor @Observable public final class ModuleHost {
    private let registry: ModuleRegistry
    private let startupLimit: Duration
    /// How long reading the account's enabled modules may take. It is a small local database read.
    private let stateReadLimit: Duration
    /// How long one lifecycle hook may run before it is cancelled, and how long `deliver(_:)` waits for all of them.
    private let lifecycleLimit: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let loggerSubsystem: String
    /// One lane per module, created on first use and kept for the life of the host, so ordering spans workspaces.
    private var lanes: [ModuleID: ModuleLane] = [:]
    private var workspace: (any ModuleWorkspace)?
    /// The open workspace's enabled modules, in Home order.
    private var active: [ModuleID] = []
    private var sessionTail: Task<Void, Never>?
    /// Queued or running `start(in:)` and `reload()` calls, cancelled by `stopAll`.
    private var pendingLoads: [UUID: Task<Void, Never>] = [:]
    private let router = CapabilityRouter()

    /// Enabled modules in Home order. Empty until a workspace starts.
    public private(set) var tiles: [ModuleTile] = []
    /// Set when the enabled-module list could not be read; `reload()` tries again.
    public private(set) var loadFailure: ModuleFailure?
    /// The module whose screen is showing. The shell shows that screen while this is set; it clears itself when that
    /// module stops being ready. Only `open(_:)` sets it, after opening the module's session, so a showing screen always
    /// has a session.
    public private(set) var openModule: ModuleID? {
        didSet {
            if openModule != oldValue { openDestination = nil }
        }
    }
    /// Where the open screen started, when it was opened at a destination the module accepted. Ends with that screen.
    private var openDestination: String?
    /// The open screen's opening (`ModuleSession.opening`): every open adds one, so each counts as new to its screen.
    private var opening = 0
    /// Activity titles waiting to be saved, newest per session. One writer saves them, so titles never pile up in the session chain.
    private var pendingTitles: [String: String?] = [:]
    private var titleWriter: Task<Void, Never>?
    /// Open sessions of enabled modules, most recently used first. Restored from the workspace after unlock.
    public private(set) var recents: [ModuleSessionRecord] = []
    /// Set when a session could not be opened, closed, or read; cleared by the next success.
    public private(set) var sessionProblem: String?
    private var sessionsByModule: [ModuleID: ModuleSessionRecord] = [:]
    /// The open workspace's Notification Center: the Notifications screen and the unread count on Home.
    public let notifications = ShellNotifications()
    /// Called once each time a module's start fails or times out, as soon as it does, with its failure (its code is safe to
    /// log; its message may hold paths) and the account the start ran in, which may no longer be the open one. The app's
    /// diagnostic log listens here rather than diffing tiles, which can miss a quick repeat.
    public var onModuleFailure: (@MainActor (ModuleID, ModuleFailure, AccountContext) -> Void)?
    /// Called once each time Clear Data's run of a module's `cleanupExternalData` throws or passes its limit, with the
    /// account it ran for, so the app can log it like the account erase's problems (ISA-68). Called as soon as it is
    /// known: a timed-out one is reported at the limit, even if the Clear Data caller has stopped waiting by then. The
    /// account erase never calls it; it returns its problems from `cleanUpExternalData(for:)` instead.
    public var onExternalCleanupProblem: (@MainActor (ModuleID, ExternalCleanupProblem, AccountContext) -> Void)?
    /// iOS notification permission and delivery, for the Permissions screen and the modules' services.
    public let systemNotifications: any SystemNotifications

    public init(
        registry: ModuleRegistry,
        startupLimit: Duration = .seconds(30),
        stateReadLimit: Duration = .seconds(10),
        lifecycleLimit: Duration = .seconds(5),
        loggerSubsystem: String = "ModuleHost",
        systemNotifications: any SystemNotifications = NoSystemNotifications(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.registry = registry
        self.startupLimit = startupLimit
        self.stateReadLimit = stateReadLimit
        self.lifecycleLimit = lifecycleLimit
        self.loggerSubsystem = loggerSubsystem
        self.systemNotifications = systemNotifications
        self.sleep = sleep
    }

    /// Reads the enabled modules and queues their starts. Returns without waiting for any module to finish starting.
    /// Calling it again for the workspace that is already running does nothing; another account's workspace replaces it.
    public func start(in workspace: any ModuleWorkspace) async {
        await session(cancelledByStopAll: true) { host in
            if let current = host.workspace {
                if current.account == workspace.account { return }
                await host.stopActive()
            }
            host.workspace = workspace
            host.notifications.attach(workspace.notificationInbox, account: workspace.account)
            await host.load()
        }
    }

    /// Tries again after `loadFailure`.
    public func reload() async {
        await session(cancelledByStopAll: true) { host in
            guard host.workspace != nil, host.loadFailure != nil else { return }
            await host.load()
        }
    }

    /// Stops every module of the open workspace and empties Home. Waits at most `startupLimit`; a module that ignores
    /// cancellation keeps its lane busy until it exits, so its next start still waits for it.
    public func stopAll() async {
        for load in pendingLoads.values { load.cancel() }
        await session(cancelledByStopAll: false) { host in await host.stopActive() }
    }

    /// The health Home shows. It reads the published tiles because lanes aren't observable: a view reading the lane directly
    /// missed a module coming back to ready (found by the ISA-23 Clear Data UI test).
    public func health(_ id: ModuleID) -> ModuleHealth? {
        tiles.first { $0.descriptor.id == id }?.health
    }

    /// The running instance, once its start succeeded.
    public func module(_ id: ModuleID) -> (any ShellModule)? {
        guard health(id) == .ready else { return nil }
        return laneHealth(id) == .ready ? lanes[id]?.readyInstance : nil
    }

    /// The lane's current health, for the host's own decisions; it can be ahead of the published tiles.
    private func laneHealth(_ id: ModuleID) -> ModuleHealth? {
        guard active.contains(id) else { return nil }
        return lanes[id]?.health
    }

    // MARK: Sessions

    /// Opens a ready module's session (reusing its open one) and shows its screen. A module that is not ready stays closed,
    /// with `sessionProblem` saying why. `destination` must already be one the module accepts. Returns whether it opened.
    /// It opens only in the account that was open when it was called: a lock and another unlock queued ahead of it win.
    @discardableResult
    public func open(_ id: ModuleID, destination: String? = nil) async -> Bool {
        guard laneHealth(id) == .ready, let account = workspace?.account else {
            if active.contains(id) { sessionProblem = "That module isn't ready yet." }
            return false
        }
        let opened = Mutex(false)
        await session(cancelledByStopAll: true) { host in
            guard host.laneHealth(id) == .ready, let workspace = host.workspace, workspace.account == account else { return }
            do {
                var record = try await host.bounded { try await workspace.sessions.openOrReuse(for: id) }
                // The module may have changed its title, or stopped, while the store was being asked.
                guard host.laneHealth(id) == .ready, host.workspace?.account == workspace.account else { return }
                let replaced = host.sessionsByModule[id]
                if let replaced, replaced.id == record.id { record.activityTitle = replaced.activityTitle }
                host.sessionsByModule[id] = record
                // The store closed the session the host still held (a close whose save outlived the state-read limit
                // but then landed), so this open replaced it.
                if let replaced, replaced.id != record.id { host.tellSessionClosed(replaced.id, of: id) }
                host.sessionProblem = nil
                host.publishRecents()
                host.openModule = id
                host.openDestination = destination
                host.opening += 1
                opened.withLock { $0 = true }
            } catch {
                host.sessionProblem = "Could not open this module. Its data was not changed."
            }
        }
        return opened.withLock { $0 }
    }

    public enum NotificationRoute: Equatable, Sendable {
        /// The module's screen is showing, at `destination` when the module accepted it, otherwise at its root.
        case opened(ModuleID, destination: String?)
        /// The module is disabled, missing from this build, or didn't become ready; the entry stays, unread, in the Notification Center.
        case moduleUnavailable(ModuleID)
        /// No such entry in this account.
        case notFound
        /// The shell locked or switched accounts while routing; nothing should react to it.
        case abandoned
    }

    /// Where `route(to:destination:)` left the user.
    public enum RouteResult: Equatable, Sendable {
        /// The module's screen is showing, at `destination` when the module accepted it, otherwise at its root.
        case opened(ModuleID, destination: String?)
        /// The module is disabled, missing from this build, or didn't become ready.
        case moduleUnavailable(ModuleID)
        /// The shell locked or switched accounts while routing; nothing should react to it.
        case abandoned
    }

    /// The shell's one way to show a module's screen at a destination (ISA-57): a notification tap, and later the in-app
    /// agent, come through here. A module bringing its own screen forward (`ShellInteraction.open(destination:)`) shares
    /// its last step (`show`) but not the wait, since that module is already running. A destination the module doesn't
    /// accept (`ShellModuleRouting`, or none at all) opens its root instead. A module still starting is waited for, up
    /// to the startup limit. It shows only in the account that was open when it was
    /// called. The app's navigation follows `openModule` (see ShellView).
    public func route(to id: ModuleID, destination: String?) async -> RouteResult {
        guard let account = workspace?.account, active.contains(id), let lane = lanes[id] else { return .moduleUnavailable(id) }
        // Everything queued in the lane (a start after unlock, say) finishes before the module's state is final.
        _ = await waitAtMost(startupLimit) { await lane.settled() }
        guard workspace?.account == account else { return .abandoned }
        return await show(id, destination: destination, in: account)
    }

    /// Shows a ready module at `destination` if it accepts it, else at its root, without waiting on its lane: a module
    /// asking for its own screen is running (and may be inside a hook of its own, which holds the lane).
    private func show(_ id: ModuleID, destination: String?, in account: AccountContext) async -> RouteResult {
        guard laneHealth(id) == .ready, let module = lanes[id]?.readyInstance else { return .moduleUnavailable(id) }
        let accepted = destination.flatMap { candidate in (module as? ShellModuleRouting)?.accepts(destination: candidate) == true ? candidate : nil }
        guard await open(id, destination: accepted) else {
            return workspace?.account == account ? .moduleUnavailable(id) : .abandoned
        }
        return .opened(id, destination: accepted)
    }

    /// A running module's `ShellInteraction.open(destination:)`: the session now showing, or nil.
    private func showForModule(_ id: ModuleID, destination: String?) async -> ModuleSession? {
        guard let account = workspace?.account, case .opened = await show(id, destination: destination, in: account) else { return nil }
        return session(for: id)
    }

    /// Opens what a notification points at, after the shell is unlocked, through `route(to:destination:)`. A destination
    /// the module no longer accepts (stale) opens the module's root instead. The entry is marked read once its module
    /// opens; if the module can't open, it stays unread for the user to find.
    public func openNotification(_ notificationID: String) async -> NotificationRoute {
        guard let workspace, let inbox = workspace.notificationInbox else { return .notFound }
        let account = workspace.account
        let entry = try? await inbox.entry(id: notificationID)
        guard self.workspace?.account == account else { return .abandoned }
        guard let entry else { return .notFound }
        switch await route(to: entry.moduleID, destination: entry.destination) {
        case let .opened(id, destination):
            await notifications.setRead(true, id: entry.id)
            return .opened(id, destination: destination)
        case let .moduleUnavailable(id):
            return .moduleUnavailable(id)
        case .abandoned:
            return .abandoned
        }
    }

    /// Closes whatever module screen is showing, without closing its session.
    public func closeScreen() { openModule = nil }

    /// The app went to the background normally: every module running now has really used its storage, which lets a data
    /// migration's old copy be removed later. A crash never calls this.
    public func confirmRunningModules() async {
        guard let workspace else { return }
        for id in active where laneHealth(id) == .ready {
            guard let descriptor = registry.entries.first(where: { $0.descriptor.id == id })?.descriptor else { continue }
            await workspace.storageConfirmed(for: descriptor)
        }
    }

    /// Tells every ready module of the open workspace about `event`, through its `ShellModuleLifecycle` hook if it has one.
    /// A module that is starting, stopping, failed, or turned off hears nothing. Each hook is queued in its module's lane,
    /// so it never runs beside that module's start, stop, or another hook, and it is skipped if that instance is no longer
    /// the ready one when its turn comes. A hook is cancelled at `lifecycleLimit`; the lane still waits for it to return,
    /// as it does for a timed-out start, so one that ignores the cancellation holds back only its own module. Returns when
    /// every hook has returned or `lifecycleLimit` has passed, whichever comes first, and never blocks the main actor.
    /// Cancelling the caller (the app's background time ran out, say) returns at once. Whichever way it returns, every
    /// hook this call queued that hasn't finished is cancelled: a running one sees cancellation, and one still waiting in
    /// its lane (behind a slow hook of the same module) never runs. So no hook starts after this call gave up, when the
    /// app's background time may already be over.
    public func deliver(_ event: AppLifecycleEvent) async {
        let limit = lifecycleLimit
        let deliveries = active.compactMap { id in laneHealth(id) == .ready ? lanes[id]?.enqueueLifecycle(.app(event), limit: limit) : nil }
        guard !deliveries.isEmpty else { return }
        await waitAtMost(limit) { for delivery in deliveries { await delivery.value } }
        for delivery in deliveries { delivery.cancel() }
    }

    /// The open session of a module, for building its screen.
    public func session(for id: ModuleID) -> ModuleSession? {
        sessionsByModule[id].map { record in
            openModule == id ? ModuleSession(id: record.id, destination: openDestination, opening: opening) : ModuleSession(id: record.id)
        }
    }

    /// Closes a session: it leaves Recents and its screen closes, but the module keeps running and keeps its data. Once
    /// the store has closed it, a ready module hears `sessionDidClose` in its lane; this returns without waiting for it.
    public func closeSession(_ sessionID: String) async {
        await session(cancelledByStopAll: false) { host in
            guard let workspace = host.workspace, let moduleID = host.sessionsByModule.first(where: { $0.value.id == sessionID })?.key else { return }
            do {
                try await host.bounded { try await workspace.sessions.close(sessionID) }
            } catch {
                host.sessionProblem = "Could not close that session."
                return
            }
            host.sessionsByModule[moduleID] = nil
            if host.openModule == moduleID { host.openModule = nil }
            host.sessionProblem = nil
            host.publishRecents()
            host.tellSessionClosed(sessionID, of: moduleID)
        }
    }

    /// Queues `sessionDidClose` for the module's ready instance, if it adopts `ShellModuleLifecycle`, and doesn't wait for
    /// it, so a slow hook never holds the session chain (a lock or sign-out behind it). The hook still has `lifecycleLimit`,
    /// and a stop or restart asked for before its turn drops it. A module that is starting, stopping, failed, or turned
    /// off hears nothing: a starting instance has built nothing for the session, and `stop()` lets go of everything.
    private func tellSessionClosed(_ sessionID: String, of moduleID: ModuleID) {
        guard active.contains(moduleID) else { return }
        _ = lanes[moduleID]?.enqueueLifecycle(.sessionClosed(sessionID: sessionID), limit: lifecycleLimit)
    }

    private func publishRecents() {
        // Ties sort by session ID, so the order never flickers.
        recents = sessionsByModule.values.filter { active.contains($0.moduleID) }.sorted {
            $0.lastActiveAtMilliseconds != $1.lastActiveAtMilliseconds ? $0.lastActiveAtMilliseconds > $1.lastActiveAtMilliseconds : $0.id < $1.id
        }
    }

    private func setActivityTitle(_ title: String?, for id: ModuleID) {
        guard let record = sessionsByModule[id], record.activityTitle != title, let workspace else { return }
        sessionsByModule[id]?.activityTitle = title
        publishRecents()
        pendingTitles[record.id] = .some(title)
        startTitleWriter(for: workspace)
    }

    /// Writes the pending titles as one batch, in the session chain. Titles set while the batch is written wait in
    /// `pendingTitles` (this writer is still set, so none starts for them); when the batch is done a new writer for them
    /// joins the back of the chain, so the last title shown is saved (ISA-75), and a page whose title keeps changing never
    /// holds a lock, a sign-out or an `open` behind its writes.
    private func startTitleWriter(for workspace: any ModuleWorkspace) {
        guard titleWriter == nil else { return }
        titleWriter = Task {
            await session(cancelledByStopAll: false) { host in
                // Only for the workspace the titles came from; after a lock or account switch they are dropped.
                guard host.workspace?.account == workspace.account else {
                    host.pendingTitles = [:]
                    host.titleWriter = nil
                    return
                }
                let titles = host.pendingTitles
                host.pendingTitles = [:]
                for (sessionID, title) in titles {
                    // Recents already shows the new title; a failed save only means it won't survive a restart.
                    _ = try? await host.bounded { try await workspace.sessions.setActivityTitle(title, for: sessionID) }
                }
                host.titleWriter = nil
                if !host.pendingTitles.isEmpty { host.startTitleWriter(for: workspace) }
            }
        }
    }

    private struct StateTimeout: Error {}

    /// Runs a workspace call with the state-read limit, so a stalled database can't hold the session chain.
    private func bounded<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task { try await operation() }
        guard await waitAtMost(stateReadLimit, for: { _ = await task.result }) else {
            task.cancel()
            throw StateTimeout()
        }
        return try await task.value
    }

    // MARK: Enablement

    public enum EnablementError: Error, Equatable {
        case noWorkspace
        case unknownModule
        /// Saving the choice took longer than the state-read limit; nothing changed.
        case saveTimedOut
    }

    /// Every module this build contains, in Home order, whether or not the account has it enabled.
    public var availableModules: [ModuleDescriptor] { registry.descriptors }

    /// The open workspace's account, or nil when none is open. Identifiers only.
    public var account: AccountContext? { workspace?.account }

    /// Whether the open workspace's account has this module enabled.
    public func isEnabled(_ id: ModuleID) -> Bool { active.contains(id) }

    /// Saves the account's choice, then starts or stops the module. Runs in order with `start(in:)` and `stopAll()`.
    /// Disabling stops the module and closes its screen but keeps its data and settings. If saving fails, nothing changes.
    public func setEnabled(_ enabled: Bool, for id: ModuleID) async throws {
        guard registry.entries.contains(where: { $0.descriptor.id == id }) else {
            guard workspace != nil else { throw EnablementError.noWorkspace }
            throw EnablementError.unknownModule
        }
        let failure = FailureBox()
        await session(cancelledByStopAll: false) { host in
            do { try await host.applyEnabled(enabled, for: id) } catch { failure.error = error }
        }
        if let error = failure.error { throw error }
    }

    private final class FailureBox {
        var error: (any Error)?
    }

    private func applyEnabled(_ enabled: Bool, for id: ModuleID) async throws {
        guard let workspace else { throw EnablementError.noWorkspace }
        // Bounded like the enabled-list read, so a stalled write can't hold stopAll behind it in the session chain.
        let saving = Task { try await workspace.setEnabled(enabled, for: id) }
        guard await waitAtMost(stateReadLimit, for: { _ = await saving.result }) else {
            saving.cancel()
            throw EnablementError.saveTimedOut
        }
        try await saving.value
        if enabled, !active.contains(id) {
            active = registry.entries.map(\.descriptor.id).filter { active.contains($0) || $0 == id }
            lane(for: id).enqueueStart(in: workspace)
        } else if !enabled, active.contains(id) {
            active.removeAll { $0 == id }
            if openModule == id { openModule = nil }
            lanes[id]?.requestStop()
            // A disabled module's session leaves Recents; its private data stays. Home updates before the close is saved.
            let record = sessionsByModule.removeValue(forKey: id)
            publishRecents()
            publish()
            if let record {
                do {
                    try await bounded { try await workspace.sessions.close(record.id) }
                } catch {
                    sessionProblem = "Turned off, but its session could not be closed; it may reappear in Recents when turned back on."
                }
            }
        }
        publish()
    }

    // MARK: Clear data

    public enum ClearDataError: Error, Equatable {
        case noWorkspace
        case unknownModule
        /// The module didn't stop within the startup limit, so its data was left alone and it was restarted.
        case moduleWouldNotStop
        /// The clear has begun but the module's own data wasn't cleared within the startup limit, or the wait was
        /// interrupted (a lock). It carries on, and the module restarts when done.
        case stillClearing
        /// Locking or switching accounts interrupted the request before anything was removed.
        case interrupted
        /// The module's own data, settings, and sessions were cleared, but its `cleanupExternalData` threw or passed the
        /// startup limit, so data it keeps outside its folder may remain. After a throw the module has restarted (if
        /// enabled); after a timeout the cleanup was cancelled and the module restarts once it returns. Clearing again
        /// runs both steps again, which is safe because both are idempotent. Also reported to `onExternalCleanupProblem`.
        case externalCleanupIncomplete(ExternalCleanupProblem)
    }

    /// Stops the module, removes its private data, settings, and sessions for this account only, runs its external-cleanup
    /// hook, and restarts it if it is enabled. Its data is never touched while an instance could still have it open.
    /// A failed external cleanup doesn't undo the rest: see `ClearDataError.externalCleanupIncomplete`.
    public func clearData(for id: ModuleID) async throws {
        guard let entry = registry.entries.first(where: { $0.descriptor.id == id }) else {
            guard workspace != nil else { throw ClearDataError.noWorkspace }
            throw ClearDataError.unknownModule
        }
        let failure = FailureBox()
        let ran = Mutex(false)
        // Cancelled by stopAll, so locking never waits behind a slow clear.
        await session(cancelledByStopAll: true) { host in
            ran.withLock { $0 = true }
            do { try await host.applyClear(entry) } catch { failure.error = error }
        }
        guard ran.withLock({ $0 }) else { throw ClearDataError.interrupted }
        if let error = failure.error { throw error }
    }

    private func applyClear(_ entry: ModuleEntry) async throws {
        guard let workspace else { throw ClearDataError.noWorkspace }
        let id = entry.descriptor.id
        if openModule == id { openModule = nil }
        let lane = lane(for: id)
        let stopped = lane.requestStop()
        // The clear runs in the lane right behind the stop, with no time limit, like a start's storage preparation: every
        // start queued later (Retry included) waits for it, so nothing starts on data it is still changing. It restarts the
        // module itself when it ends. `claim` settles a stop that ends just as the limit runs out: the clear runs, or never.
        let claim = Mutex(ClearClaim.waiting)
        let outcome = Mutex<Result<Void, any Error>?>(nil)
        let progress = ClearProgress()
        lane.enqueue { [weak self] _ in
            defer { progress.finish() }
            guard claim.withLock({ if $0 == .waiting { $0 = .clearing; return true }; return false }), let self else { return }
            do {
                try await self.clear(entry, in: workspace, progress: progress)
                outcome.withLock { $0 = .success(()) }
            } catch {
                outcome.withLock { $0 = .failure(error) }
            }
            self.restartIfEnabled(id, lane: lane, in: workspace)
        }
        let stoppedInTime = await waitAtMost(startupLimit, for: { await stopped.value })
        if !stoppedInTime, claim.withLock({ if $0 == .waiting { $0 = .abandoned; return true }; return false }) {
            restartIfEnabled(id, lane: lane, in: workspace)
            throw Task.isCancelled ? ClearDataError.interrupted : ClearDataError.moduleWouldNotStop
        }
        // "Still clearing" is only for the module's own data not being done in time.
        guard await waitAtMost(startupLimit, for: { for await _ in progress.ownDataCleared { break } }) else { throw ClearDataError.stillClearing }
        // What's left is the external cleanup, which has its own limit, so this follows its verdict rather than a second
        // clock: one that ran out told the user "still clearing" and never that data was left behind (ISA-68 review).
        for await problem in progress.cleanupGaveUp { throw ClearDataError.externalCleanupIncomplete(problem) }
        // No outcome yet means this wait was cancelled (a lock): the clear carries on in the lane.
        guard let result = outcome.withLock({ $0 }) else { throw ClearDataError.stillClearing }
        try result.get()
    }

    private enum ClearClaim { case waiting, clearing, abandoned }

    /// What a clear running in the lane tells the caller waiting for it: that the module's own data is cleared, and that
    /// its external cleanup ran out of time, which is known before the cleanup returns. Both end when the clear ends.
    private final class ClearProgress: Sendable {
        let ownDataCleared: AsyncStream<Void>
        let cleanupGaveUp: AsyncStream<ExternalCleanupProblem>
        private let ownData: AsyncStream<Void>.Continuation
        private let gaveUp: AsyncStream<ExternalCleanupProblem>.Continuation

        init() {
            (ownDataCleared, ownData) = AsyncStream.makeStream(of: Void.self)
            (cleanupGaveUp, gaveUp) = AsyncStream.makeStream(of: ExternalCleanupProblem.self)
        }

        func dataCleared() { ownData.finish() }
        func cleanupTimedOut() { gaveUp.yield(.timedOut) }
        func finish() {
            ownData.finish()
            gaveUp.finish()
        }
    }

    /// Runs inside the module's lane, with no instance running, and has no time limit: giving up early would let the
    /// restarted module write data that the late clear then deletes.
    private func clear(_ entry: ModuleEntry, in workspace: any ModuleWorkspace, progress: ClearProgress) async throws {
        if self.workspace?.account == workspace.account {
            sessionsByModule[entry.descriptor.id] = nil
            publishRecents()
        }
        try await workspace.clearData(for: entry.descriptor)
        progress.dataCleared()
        guard let cleanup = entry.cleanupExternalData else { return }
        // The module's own data is already gone and stays gone whatever happens here; a problem is reported, not undone.
        if let problem = await runExternalCleanup(cleanup, for: workspace.account, of: entry.descriptor.id, progress: progress) {
            throw ClearDataError.externalCleanupIncomplete(problem)
        }
    }

    /// Clear Data's run of a cleanup, with the erase path's limit: past `startupLimit` it is cancelled and reported as
    /// timed out at once, to the app and to the waiting caller. It still returns before this does, so the lane (and the
    /// module's restart) waits for it, as it does for a timed-out erase cleanup: a module never runs beside a cleanup of
    /// its own external data.
    private func runExternalCleanup(_ cleanup: @escaping @Sendable (AccountContext) async throws -> Void, for account: AccountContext, of id: ModuleID, progress: ClearProgress) async -> ExternalCleanupProblem? {
        let run = Task { try await cleanup(account) }
        let problem: ExternalCleanupProblem?
        if await waitAtMost(startupLimit, for: { _ = await run.result }) {
            problem = (try? await run.value) == nil ? .failed : nil
        } else if Task.isCancelled {
            // `waitAtMost` also returns early when this task is cancelled; that isn't the limit running out, so the cleanup
            // is judged by how it ends. Nothing cancels a lane operation today; this keeps a future one from being
            // logged as a timeout.
            run.cancel()
            problem = (try? await run.value) == nil ? .failed : nil
        } else {
            run.cancel()
            problem = .timedOut
        }
        if let problem { onExternalCleanupProblem?(id, problem, account) }
        if problem == .timedOut { progress.cleanupTimedOut() }
        _ = await run.result
        return problem
    }

    /// Settings may have turned the module on or off while it was being cleared, so this reads the current choice.
    private func restartIfEnabled(_ id: ModuleID, lane: ModuleLane, in workspace: any ModuleWorkspace) {
        guard active.contains(id), self.workspace?.account == workspace.account else { return }
        lane.enqueueStart(in: workspace)
    }

    // MARK: Account erase

    /// Why one module's external cleanup didn't finish. Typed, so the app can log it without any free text.
    public enum ExternalCleanupProblem: Equatable, Sendable {
        /// The cleanup threw.
        case failed
        /// The wait ran out first. The cleanup was cancelled, but it may still finish later in the module's lane.
        case timedOut
    }

    /// For erasing `account`: runs every registered module's `cleanupExternalData`, enabled or not, since a module the
    /// account turned off may still have left data outside its folder. Needs no open workspace, and builds no module
    /// instance. Best effort: a failure never stops the other modules' cleanups. Each runs in its module's lane, like
    /// Clear Data, so it never overlaps a stop that outlived `stopAll()`'s limit. The whole call waits at most
    /// `startupLimit`; a cleanup still running then is cancelled. Cancellation is cooperative: one that ignores it keeps
    /// its lane busy until it returns, so the module's next start still waits behind it and the lane's order holds.
    /// The caller has already stopped the account's modules. Returns the modules whose cleanup didn't finish; an empty
    /// result means all of them did.
    public func cleanUpExternalData(for account: AccountContext) async -> [ModuleID: ExternalCleanupProblem] {
        let succeeded = Mutex<[ModuleID: Bool]>([:])
        var runs: [(id: ModuleID, run: Task<Void, Never>)] = []
        for entry in registry.entries {
            guard let cleanup = entry.cleanupExternalData else { continue }
            let id = entry.descriptor.id
            let run = lane(for: id).enqueue { _ in
                let ok = (try? await cleanup(account)) != nil
                succeeded.withLock { $0[id] = ok }
            }
            runs.append((id, run))
        }
        guard !runs.isEmpty else { return [:] }
        let tasks = runs.map(\.run)
        await waitAtMost(startupLimit) { for task in tasks { await task.value } }
        let finished = succeeded.withLock { $0 }
        var problems: [ModuleID: ExternalCleanupProblem] = [:]
        for (id, run) in runs {
            switch finished[id] {
            case true?: break
            case false?: problems[id] = .failed
            case nil:
                problems[id] = .timedOut
                run.cancel()
            }
        }
        return problems
    }

    /// Starts a failed module again with a fresh instance. Ignored in any other state.
    public func retry(_ id: ModuleID) {
        guard let workspace, active.contains(id), let lane = lanes[id], lane.canRetry else { return }
        lane.enqueueStart(in: workspace)
    }

    // MARK: Workspace session

    private func session(cancelledByStopAll: Bool, _ operation: @escaping @MainActor (ModuleHost) async -> Void) async {
        let previous = sessionTail
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.pendingLoads[token] = nil }
            if cancelledByStopAll, Task.isCancelled { return }
            await operation(self)
        }
        sessionTail = task
        if cancelledByStopAll { pendingLoads[token] = task }
        await task.value
    }

    private func load() async {
        guard let workspace else { return }
        // Bounded, so a stalled read can't hold up stopAll or the next start behind it in the session chain.
        let descriptors = registry.descriptors
        let reading = Task { try await workspace.enabledModules(among: descriptors) }
        let finished = await waitAtMost(stateReadLimit) { _ = await reading.result }
        guard !Task.isCancelled else {
            reading.cancel()
            return
        }
        guard finished else {
            reading.cancel()
            loadFailure = ModuleFailure(.stateUnavailable, message: "Reading enabled modules took longer than \(stateReadLimit)")
            publish()
            return
        }
        let enabled: Set<ModuleID>
        switch await reading.result {
        case .success(let value):
            enabled = value
        case .failure(let error):
            loadFailure = ModuleFailure(.stateUnavailable, message: String(describing: type(of: error)))
            publish()
            return
        }
        guard self.workspace?.account == workspace.account else { return }
        loadFailure = nil
        // Reconcile with what is already active: Settings can enable a module while an earlier read had failed.
        let previous = Set(active)
        active = registry.entries.map(\.descriptor.id).filter { enabled.contains($0) }
        for id in active where !previous.contains(id) { lane(for: id).enqueueStart(in: workspace) }
        for id in previous where !enabled.contains(id) {
            if openModule == id { openModule = nil }
            lanes[id]?.requestStop()
        }
        // Restore Recents. A failed read leaves it empty and says so; the sessions stay on disk and opening a module finds its own.
        do {
            let records = try await bounded { try await workspace.sessions.openSessions() }
            if self.workspace?.account == workspace.account {
                sessionsByModule = Dictionary(records.map { ($0.moduleID, $0) }, uniquingKeysWith: { $0.lastActiveAtMilliseconds >= $1.lastActiveAtMilliseconds ? $0 : $1 })
            }
        } catch {
            sessionProblem = "Could not restore Recents. Opening a module still finds its session."
        }
        publishRecents()
        publish()
    }

    private func stopActive() async {
        let stopping = active
        workspace = nil
        active = []
        loadFailure = nil
        sessionsByModule = [:]
        pendingTitles = [:]
        sessionProblem = nil
        openModule = nil
        notifications.detach()
        publishRecents()
        publish()
        let stops = stopping.compactMap { lanes[$0]?.requestStop() }
        guard !stops.isEmpty else { return }
        await waitAtMost(startupLimit) { for stop in stops { await stop.value } }
    }

    /// Runs `work` and returns when it finishes, when `limit` passes, or when the caller is cancelled, whichever comes first.
    /// Returns false when the limit ran out. `work` keeps running afterwards.
    @discardableResult
    private func waitAtMost(_ limit: Duration, for work: @escaping @Sendable () async -> Void) async -> Bool {
        let sleep = sleep
        let timer = Task { try await sleep(limit) }
        let finished = Mutex(false)
        Task {
            await work()
            finished.withLock { $0 = true }
            timer.cancel()
        }
        _ = await withTaskCancellationHandler {
            await timer.result
        } onCancel: {
            timer.cancel()
        }
        // Work that finished as the limit ran out counts as finished.
        return finished.withLock { $0 }
    }

    private func lane(for id: ModuleID) -> ModuleLane {
        if let lane = lanes[id] { return lane }
        let entry = registry.entries.first { $0.descriptor.id == id }!
        let lane = ModuleLane(
            entry: entry,
            startupLimit: startupLimit,
            sleep: sleep,
            loggerSubsystem: loggerSubsystem,
            router: router,
            systemNotifications: systemNotifications,
            onChange: { [weak self] in self?.publish() },
            onReturnHome: { [weak self] id in
                if self?.openModule == id { self?.openModule = nil }
            },
            onActivityTitle: { [weak self] id, title in self?.setActivityTitle(title, for: id) },
            onOpen: { [weak self] id, destination in await self?.showForModule(id, destination: destination) },
            onNotificationPosted: { [weak self] in self?.notifications.didPost() },
            onFailure: { [weak self] id, failure, account in self?.onModuleFailure?(id, failure, account) }
        )
        lanes[id] = lane
        return lane
    }

    private func publish() {
        tiles = active.compactMap { id in lanes[id].map { ModuleTile(descriptor: $0.entry.descriptor, health: $0.health, badge: $0.badge) } }
        if let openModule, laneHealth(openModule) != .ready { self.openModule = nil }
    }
}
