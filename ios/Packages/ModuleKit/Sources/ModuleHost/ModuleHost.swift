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
        case stateUnavailable = "state_unavailable"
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
    public var id: ModuleID { descriptor.id }
}

/// Starts the enabled modules of one unlocked workspace and tracks each one's health.
///
/// Every module starts in its own task with its own result, so one failure or slow start never holds back another module or Home.
/// A start that outlives `startupLimit` is cancelled and the module stopped. Each startup attempt builds a fresh instance,
/// and Retry is accepted only once the previous attempt's work has exited, so two copies of a module never run at once.
/// Work `stopAll` leaves behind (a start it gave up waiting for, or a ready module's `stop()`) is remembered, and the next start
/// of that module waits for it to finish before building anything. This holds across accounts too, since a module's code may hold
/// process-wide resources whatever account it ran for.
@MainActor @Observable public final class ModuleHost {
    private final class Slot {
        let entry: ModuleEntry
        var attempt = 0
        var health: ModuleHealth = .starting
        var instance: (any ShellModule)?
        var runner: Task<Void, Never>?

        init(entry: ModuleEntry) { self.entry = entry }
    }

    private enum Outcome {
        case ready(any ShellModule)
        case failed(ModuleFailure)
    }

    private let registry: ModuleRegistry
    private let startupLimit: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let loggerSubsystem: String
    private var workspace: (any ModuleWorkspace)?
    private var slots: [ModuleID: Slot] = [:]
    private var order: [ModuleID] = []
    /// Host-wide and ever-increasing, so a result from before `stopAll` can never match a later slot's attempt.
    private var lastAttempt = 0
    /// Bumped by `start` and `stopAll`; a load whose generation is no longer current starts nothing.
    private var generation = 0
    private var isLoading = false
    /// Work `stopAll` left running for each module, removed as each piece finishes. A new start of that module waits for these first.
    private var lingering: [ModuleID: [UUID: Task<Void, Never>]] = [:]

    /// Enabled modules in Home order. Empty until a workspace starts.
    public private(set) var tiles: [ModuleTile] = []
    /// Set when the enabled-module list could not be read; `reload()` tries again.
    public private(set) var loadFailure: ModuleFailure?

    public init(
        registry: ModuleRegistry,
        startupLimit: Duration = .seconds(30),
        loggerSubsystem: String = "ModuleHost",
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.registry = registry
        self.startupLimit = startupLimit
        self.loggerSubsystem = loggerSubsystem
        self.sleep = sleep
    }

    /// Reads the enabled modules and begins starting them. Returns without waiting for any module to finish.
    /// Calling it again for the workspace that is already running does nothing.
    public func start(in workspace: any ModuleWorkspace) async {
        if let current = self.workspace {
            if current.account == workspace.account { return }
            await stopAll()
        }
        self.workspace = workspace
        generation += 1
        await load()
    }

    /// Tries again after `loadFailure`. Ignored while a load is already running.
    public func reload() async {
        guard workspace != nil, loadFailure != nil, !isLoading else { return }
        await load()
    }

    public func health(_ id: ModuleID) -> ModuleHealth? { slots[id]?.health }

    /// The running instance, once its start succeeded.
    public func module(_ id: ModuleID) -> (any ShellModule)? { slots[id]?.instance }

    /// Starts a failed module again with a fresh instance. Ignored in any other state.
    public func retry(_ id: ModuleID) {
        guard let slot = slots[id], case .failed = slot.health else { return }
        launch(slot)
    }

    /// Cancels every start in progress and stops every running module. Tiles become empty.
    /// Waits at most `startupLimit` for cancelled starts to exit; one that ignores cancellation is abandoned here and still stopped when it finally exits.
    public func stopAll() async {
        let current = Array(slots.values)
        workspace = nil
        slots = [:]
        order = []
        tiles = []
        loadFailure = nil
        generation += 1
        var leftovers: [Task<Void, Never>] = []
        for slot in current {
            let id = slot.entry.descriptor.id
            slot.attempt = nextAttempt()
            if let runner = slot.runner {
                runner.cancel()
                leftovers.append(remember(runner, for: id))
            }
            if let instance = slot.instance {
                // Tracked like a runner, so a start that arrives while this stop is still running waits for it.
                slot.instance = nil
                leftovers.append(remember(Task { await instance.stop() }, for: id))
            }
        }
        if !leftovers.isEmpty {
            let waits = leftovers
            await Self.first(of: { () async -> Void in for task in waits { await task.value } }, orAfter: startupLimit, sleep: sleep)
        }
    }

    /// Records `task` as leftover work for `id` until it finishes.
    private func remember(_ task: Task<Void, Never>, for id: ModuleID) -> Task<Void, Never> {
        let token = UUID()
        lingering[id, default: [:]][token] = task
        Task { [weak self] in
            await task.value
            self?.forget(token, for: id)
        }
        return task
    }

    private func forget(_ token: UUID, for id: ModuleID) {
        lingering[id]?[token] = nil
        if lingering[id]?.isEmpty == true { lingering[id] = nil }
    }

    private func load() async {
        guard let workspace else { return }
        let loadGeneration = generation
        isLoading = true
        defer { if loadGeneration == generation { isLoading = false } }
        let enabled: Set<ModuleID>
        do {
            enabled = try await workspace.enabledModules(among: registry.descriptors)
        } catch {
            guard loadGeneration == generation else { return }
            loadFailure = ModuleFailure(.stateUnavailable, message: String(describing: type(of: error)))
            return
        }
        guard loadGeneration == generation else { return }
        loadFailure = nil
        let entries = registry.entries.filter { enabled.contains($0.descriptor.id) }
        order = entries.map(\.descriptor.id)
        slots = Dictionary(uniqueKeysWithValues: entries.map { ($0.descriptor.id, Slot(entry: $0)) })
        for id in order { launch(slots[id]!) }
    }

    private func launch(_ slot: Slot) {
        guard let workspace else { return }
        slot.attempt = nextAttempt()
        let attempt = slot.attempt
        let id = slot.entry.descriptor.id
        let prior = Array(lingering[id]?.values ?? [:].values)
        set(slot, .starting)
        let entry = slot.entry
        let limit = startupLimit
        let sleep = sleep
        let subsystem = loggerSubsystem
        let onStopping: @Sendable (ModuleFailure) async -> Void = { [weak self] failure in
            await self?.markStopping(id, attempt: attempt, failure)
        }
        slot.runner = Task { [weak self] in
            let outcome = await Self.run(entry, in: workspace, after: prior, limit: limit, sleep: sleep, loggerSubsystem: subsystem, onStopping: onStopping)
            await self?.finish(id, attempt: attempt, outcome)
        }
    }

    private func markStopping(_ id: ModuleID, attempt: Int, _ failure: ModuleFailure) {
        guard let slot = slots[id], slot.attempt == attempt else { return }
        set(slot, .stopping(failure))
    }

    private func nextAttempt() -> Int {
        lastAttempt += 1
        return lastAttempt
    }

    private func finish(_ id: ModuleID, attempt: Int, _ outcome: Outcome) async {
        guard let slot = slots[id], slot.attempt == attempt else {
            // The attempt was abandoned by stopAll or replaced; a module that started anyway must not keep running.
            if case .ready(let instance) = outcome { await instance.stop() }
            return
        }
        slot.runner = nil
        switch outcome {
        case .ready(let instance):
            slot.instance = instance
            set(slot, .ready)
        case .failed(let failure):
            set(slot, .failed(failure))
        }
    }

    private func set(_ slot: Slot, _ health: ModuleHealth) {
        slot.health = health
        tiles = order.compactMap { id in slots[id].map { ModuleTile(descriptor: $0.entry.descriptor, health: $0.health) } }
    }

    /// One startup attempt, off the main actor: prepare storage, build the module, and race its start against the limit.
    @concurrent private static func run(
        _ entry: ModuleEntry,
        in workspace: any ModuleWorkspace,
        after prior: [Task<Void, Never>],
        limit: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        loggerSubsystem: String,
        onStopping: @escaping @Sendable (ModuleFailure) async -> Void
    ) async -> Outcome {
        let descriptor = entry.descriptor
        if !prior.isEmpty {
            // Never build a second instance beside an earlier start that is still running. Waiting counts toward the startup limit.
            let exited: Void? = await first(of: { () async -> Void in for task in prior { await task.value } }, orAfter: limit, sleep: sleep)
            if exited == nil {
                return .failed(ModuleFailure(.startupTimeout, message: "An earlier run of this module is still stopping"))
            }
        }
        let root: URL
        do {
            root = try await workspace.storageRoot(for: descriptor)
        } catch let failure as ModuleFailure {
            return .failed(failure)
        } catch {
            return .failed(ModuleFailure(.storageUnavailable, message: String(describing: type(of: error))))
        }
        if Task.isCancelled { return .failed(ModuleFailure(.startupFailed, message: "Cancelled")) }

        let context = ModuleContext(
            moduleID: descriptor.id,
            account: workspace.account,
            storage: ModuleStorage(rootURL: root),
            logger: ModuleLogger(subsystem: loggerSubsystem, moduleID: descriptor.id)
        )
        let module = entry.make(context)
        // Unstructured on purpose: a module that ignores cancellation must not keep this attempt from reporting its timeout.
        let work = Task.detached { try await module.start() }

        let first = await withTaskCancellationHandler {
            await race(work, limit: limit, sleep: sleep)
        } onCancel: {
            work.cancel()
        }

        switch first {
        case .finished(.success):
            if Task.isCancelled {
                await module.stop()
                return .failed(ModuleFailure(.startupFailed, message: "Cancelled"))
            }
            return .ready(module)
        case .finished(.failure(let error)):
            await module.stop()
            return .failed(ModuleFailure(.startupFailed, message: String(describing: type(of: error))))
        case .timedOut:
            let failure = ModuleFailure(.startupTimeout, message: "Start took longer than \(limit)")
            work.cancel()
            await onStopping(failure)
            _ = await work.result
            await module.stop()
            return .failed(failure)
        }
    }

    private enum Race: Sendable {
        case finished(Result<Void, Error>)
        case timedOut
    }

    /// Whichever comes first: the start finishing, or the limit running out. Neither side waits for the other.
    private nonisolated static func race(_ work: Task<Void, Error>, limit: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) async -> Race {
        await first(of: { .finished(await work.result) }, orAfter: limit, sleep: sleep) ?? .timedOut
    }

    /// Runs `operation` and returns its value, or nil once `limit` passes or the caller is cancelled, without waiting for the other side to finish.
    @discardableResult
    private nonisolated static func first<T: Sendable>(of operation: @escaping @Sendable () async -> T, orAfter limit: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) async -> T? {
        let once = ResumeOnce<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                once.attach(continuation)
                let timer = Task {
                    do {
                        try await sleep(limit)
                        once.resume(nil)
                    } catch {}
                }
                once.onFinish { timer.cancel() }
                Task {
                    let value = await operation()
                    once.resume(value)
                }
            }
        } onCancel: {
            once.resume(nil)
        }
    }

    /// Resumes a continuation exactly once, even when the first answer (such as a cancellation) arrives before the continuation exists.
    private final class ResumeOnce<T: Sendable>: Sendable {
        private struct State {
            var continuation: CheckedContinuation<T?, Never>?
            var answer: T??
            var finished = false
            var onFinish: (@Sendable () -> Void)?
        }
        private let state = Mutex(State())

        func attach(_ continuation: CheckedContinuation<T?, Never>) {
            let early = state.withLock { s -> T?? in
                if let answer = s.answer { s.finished = true; return answer }
                s.continuation = continuation
                return nil
            }
            if let early { continuation.resume(returning: early) }
        }

        func onFinish(_ action: @escaping @Sendable () -> Void) {
            let runNow = state.withLock { s -> Bool in
                if s.finished { return true }
                s.onFinish = action
                return false
            }
            if runNow { action() }
        }

        func resume(_ value: T?) {
            let ready = state.withLock { s -> (CheckedContinuation<T?, Never>, (@Sendable () -> Void)?)? in
                guard !s.finished, s.answer == nil else { return nil }
                guard let continuation = s.continuation else { s.answer = .some(value); return nil }
                s.finished = true
                s.continuation = nil
                defer { s.onFinish = nil }
                return (continuation, s.onFinish)
            }
            guard let (continuation, action) = ready else { return }
            action?()
            continuation.resume(returning: value)
        }
    }
}
