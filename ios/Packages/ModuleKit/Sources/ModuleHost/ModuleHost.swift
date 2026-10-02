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
    /// The module whose screen is showing. Home binds its navigation to this; it clears itself when that module stops being ready.
    /// Only `open(_:)` sets it, after opening the module's session, so a showing screen always has a session.
    public private(set) var openModule: ModuleID? {
        didSet {
            if openModule != oldValue {
                isFullScreen = false
                openDestination = nil
            }
        }
    }
    /// Where the open screen started, when it was opened from a notification. Ends with that screen.
    private var openDestination: String?
    /// Activity titles waiting to be saved, newest per session. One writer saves them, so titles never pile up in the session chain.
    private var pendingTitles: [String: String?] = [:]
    private var titleWriter: Task<Void, Never>?
    /// Open sessions of enabled modules, most recently used first. Restored from the workspace after unlock.
    public private(set) var recents: [ModuleSessionRecord] = []
    /// Whether the open module asked to hide the shell bar. Ends whenever its screen closes, and `exitFullScreen()` can always end it.
    public private(set) var isFullScreen = false
    /// Set when a session could not be opened, closed, or read; cleared by the next success.
    public private(set) var sessionProblem: String?
    private var sessionsByModule: [ModuleID: ModuleSessionRecord] = [:]
    /// The open workspace's Notification Center: the Notifications screen and the unread count on Home.
    public let notifications = ShellNotifications()
    /// Called once each time a module's start fails or times out, as soon as it does, with its failure (its code is safe to
    /// log; its message may hold paths) and the account the start ran in, which may no longer be the open one. The app's
    /// diagnostic log listens here rather than diffing tiles, which can miss a quick repeat.
    public var onModuleFailure: (@MainActor (ModuleID, ModuleFailure, AccountContext) -> Void)?
    /// iOS notification permission and delivery, for the Permissions screen and the modules' services.
    public let systemNotifications: any SystemNotifications

    public init(
        registry: ModuleRegistry,
        startupLimit: Duration = .seconds(30),
        stateReadLimit: Duration = .seconds(10),
        loggerSubsystem: String = "ModuleHost",
        systemNotifications: any SystemNotifications = NoSystemNotifications(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.registry = registry
        self.startupLimit = startupLimit
        self.stateReadLimit = stateReadLimit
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
                if let current = host.sessionsByModule[id], current.id == record.id { record.activityTitle = current.activityTitle }
                host.sessionsByModule[id] = record
                host.sessionProblem = nil
                host.publishRecents()
                host.openModule = id
                host.openDestination = destination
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

    /// Opens what a notification points at, after the shell is unlocked. A destination the module no longer accepts (stale)
    /// opens the module's root instead. A module still starting is waited for, up to the startup limit. The entry is marked
    /// read once its module opens; if the module can't open, it stays unread for the user to find.
    public func openNotification(_ notificationID: String) async -> NotificationRoute {
        guard let workspace, let inbox = workspace.notificationInbox else { return .notFound }
        let account = workspace.account
        let entry = try? await inbox.entry(id: notificationID)
        guard self.workspace?.account == account else { return .abandoned }
        guard let entry else { return .notFound }
        let id = entry.moduleID
        guard active.contains(id), let lane = lanes[id] else { return .moduleUnavailable(id) }
        // Everything queued in the lane (a start after unlock, say) finishes before the module's state is final.
        _ = await waitAtMost(startupLimit) { await lane.settled() }
        guard self.workspace?.account == account else { return .abandoned }
        guard laneHealth(id) == .ready, let module = lane.readyInstance else { return .moduleUnavailable(id) }
        let destination = entry.destination.flatMap { candidate in (module as? ShellModuleRouting)?.accepts(destination: candidate) == true ? candidate : nil }
        guard await open(id, destination: destination) else {
            return self.workspace?.account == account ? .moduleUnavailable(id) : .abandoned
        }
        await notifications.setRead(true, id: entry.id)
        return .opened(id, destination: destination)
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

    /// The open session of a module, for building its screen.
    public func session(for id: ModuleID) -> ModuleSession? {
        sessionsByModule[id].map { ModuleSession(id: $0.id, destination: openModule == id ? openDestination : nil) }
    }

    /// Closes a session: it leaves Recents and its screen closes, but the module keeps running and keeps its data.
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
        }
    }

    /// Brings the shell bar back. Always available, so a module can't hide the shell's controls for good.
    public func exitFullScreen() { isFullScreen = false }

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
        guard titleWriter == nil else { return }
        titleWriter = Task {
            await session(cancelledByStopAll: false) { host in
                defer { host.titleWriter = nil }
                // Only for the workspace the titles came from; after a lock or account switch they are dropped.
                guard host.workspace?.account == workspace.account else {
                    host.pendingTitles = [:]
                    return
                }
                let titles = host.pendingTitles
                host.pendingTitles = [:]
                for (sessionID, title) in titles {
                    // Recents already shows the new title; a failed save only means it won't survive a restart.
                    _ = try? await host.bounded { try await workspace.sessions.setActivityTitle(title, for: sessionID) }
                }
            }
        }
    }

    private func requestFullScreen(_ on: Bool, for id: ModuleID) {
        guard openModule == id else { return }
        isFullScreen = on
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
        /// The clear has begun but the wait for it ran out or was interrupted. It carries on, and the module restarts when done.
        case stillClearing
        /// Locking or switching accounts interrupted the request before anything was removed.
        case interrupted
    }

    /// Stops the module, removes its private data, settings, and sessions for this account only, runs its external-cleanup
    /// hook, and restarts it if it is enabled. Its data is never touched while an instance could still have it open.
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
        let clearing = lane.enqueue { [weak self] _ in
            guard claim.withLock({ if $0 == .waiting { $0 = .clearing; return true }; return false }), let self else { return }
            do {
                try await self.clear(entry, in: workspace)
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
        guard await waitAtMost(startupLimit, for: { await clearing.value }) else { throw ClearDataError.stillClearing }
        try outcome.withLock { $0 }?.get()
    }

    private enum ClearClaim { case waiting, clearing, abandoned }

    /// Runs inside the module's lane, with no instance running, and has no time limit: giving up early would let the
    /// restarted module write data that the late clear then deletes.
    private func clear(_ entry: ModuleEntry, in workspace: any ModuleWorkspace) async throws {
        if self.workspace?.account == workspace.account {
            sessionsByModule[entry.descriptor.id] = nil
            publishRecents()
        }
        try await workspace.clearData(for: entry.descriptor)
        if let cleanup = entry.cleanupExternalData {
            // Best effort: the module's own data is already gone; a leftover external item doesn't bring it back.
            try? await cleanup(workspace.account)
        }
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
            onFullScreen: { [weak self] id, on in self?.requestFullScreen(on, for: id) },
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

/// Every start and stop of one module, run strictly one after another.
@MainActor private final class ModuleLane {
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
    private let onNotificationPosted: @MainActor @Sendable () -> Void
    private let onFailure: @MainActor (ModuleID, ModuleFailure, AccountContext) -> Void

    /// The open run: from building the instance until it is closed, right before `stop()`.
    private var run: ModuleRun?
    /// Set by the running instance; cleared when its run closes.
    private(set) var badge: Int?

    private var tail: Task<Void, Never>?
    private var pendingOperations = 0
    private var queuedStarts = 0
    /// Bumped by every stop request. A start queued before the latest request never runs; one already running stops.
    private var stopEpoch = 0
    /// The in-flight start's work and its timer, so a stop request can cancel both at once.
    private var running: (work: Task<Void, Error>, timer: Task<Void, Error>)?
    /// Storage preparation (which may run a data migration) for the start in progress, so a stop request can cancel it.
    private var preparing: Task<URL, Error>?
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
        let epoch = stopEpoch
        queuedStarts += 1
        enqueue { lane in
            lane.queuedStarts -= 1
            guard lane.stopEpoch == epoch else { return }
            // An instance that is already running is kept, so no caller can ever start a second one beside it.
            if case .ready = lane.state { return }
            await lane.runStart(in: workspace, epoch: epoch)
        }
        onChange()
    }

    /// Cancels the running start at once, skips any start queued before now, and queues a stop of a ready instance.
    @discardableResult
    func requestStop() -> Task<Void, Never> {
        stopEpoch += 1
        running?.work.cancel()
        running?.timer.cancel()
        preparing?.cancel()
        return enqueue { lane in await lane.runStop() }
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

    private func runStart(in workspace: any ModuleWorkspace, epoch: Int) async {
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
        guard stopEpoch == epoch else {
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

        let stopRequested = stopEpoch != epoch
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
