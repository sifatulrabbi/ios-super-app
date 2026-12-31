import Foundation
import SwiftUI
import UIKit
import ModuleHost

/// The shell's part of a trip to the background and back: the auto-lock clock and decision (and, on return to Home, the
/// session check). `RootCoordinator` is the real one.
protocol ShellLifecycleCoordinator: AnyObject {
    func didEnterBackground()
    func willEnterForeground()
}

extension RootCoordinator: ShellLifecycleCoordinator {}

/// The modules' part. `ModuleHost` is the real one.
protocol ModuleLifecycleTarget: AnyObject {
    func confirmRunningModules() async
    func deliver(_ event: AppLifecycleEvent) async
}

extension ModuleHost: ModuleLifecycleTarget {}

/// One granted stretch of iOS background time.
struct BackgroundTaskToken: Hashable {
    let rawValue: Int
}

/// Asks iOS for a few seconds to finish work after the app leaves the screen. This is a finite background task, not a
/// background mode: it only lets work already started finish (V1 spec has no background execution of its own; the app's
/// one background mode, `audio`, is for the Browser's media, ISA-90).
protocol BackgroundTaskRunning: AnyObject {
    /// nil when iOS won't grant the time. `expiration` runs on the main thread when the time is nearly up; the task must
    /// be ended then.
    func begin(name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken?
    func end(_ token: BackgroundTaskToken)
}

/// The real one.
final class UIKitBackgroundTasks: BackgroundTaskRunning {
    func begin(name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken? {
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { expiration() }
        return id == .invalid ? nil : BackgroundTaskToken(rawValue: id.rawValue)
    }

    func end(_ token: BackgroundTaskToken) {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token.rawValue))
    }
}

/// Grants nothing, for tests that aren't about background time.
final class NoBackgroundTasks: BackgroundTaskRunning {
    func begin(name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken? { nil }
    func end(_ token: BackgroundTaskToken) {}
}

/// Ends one background task exactly once, whichever comes first: the work finishing or iOS's expiry.
private final class BackgroundTaskEnding {
    private let runner: any BackgroundTaskRunning
    var token: BackgroundTaskToken?
    private var ended = false

    init(runner: any BackgroundTaskRunning) { self.runner = runner }

    func end() {
        guard !ended, let token else { return }
        ended = true
        runner.end(token)
    }
}

/// Turns what iOS reports (scene phases and memory warnings) into the shell's and the modules' reactions, in a fixed order
/// (ISA-58). Nothing here waits on the main thread: the shell's part is synchronous and quick, and the modules' part runs
/// in a task that the host bounds.
///
/// - Background: the coordinator starts its auto-lock clock, then the running modules are confirmed (a normal trip to the
///   background proves they really used their storage) and only then told. Both run inside one iOS background task, so
///   the app stays awake for them; when iOS's time runs out the task ends at once and the hooks are cancelled.
/// - Back to active: the coordinator decides the lock first, in the same update (and checks the session if Home stays), so
///   nothing about either changes; then the modules are told. A lock hides the screen but the modules keep running, so
///   they hear the return whether or not it locked. Only a return after a background counts: `.active` also follows a
///   brief `.inactive` (Control Center, a system alert) with no background in between, and modules hear nothing then.
/// - Memory warning: handed to the host at once, not queued behind the storage confirmation or a background or return
///   delivery, so one module's slow hook never delays another module's warning. Within one module it still waits for
///   that module's running hook, since a module's hooks never overlap.
///
/// Background and return deliveries are chained, so the modules always hear them in the order they happened. Waiting
/// for the confirmation is bounded by `confirmationLimit` and ended by iOS's expiry, so a confirmation that never
/// finishes can't stall the chain.
final class AppLifecycle {
    private let coordinator: any ShellLifecycleCoordinator
    private let modules: any ModuleLifecycleTarget
    private let center: NotificationCenter
    private var memoryWarningObserver: (any NSObjectProtocol)?
    /// True from a background until the next return to active.
    private var inBackground = false
    /// The last background or return delivery; the next one waits for it.
    private var sceneDelivery: Task<Void, Never>?
    private var memoryDelivery: Task<Void, Never>?
    /// Ends the background tasks taken so far, each after its own work; awaiting it waits for all of them.
    private var backgroundTaskEnds: Task<Void, Never>?

    private let backgroundTasks: any BackgroundTaskRunning
    /// How long telling the modules waits for the storage confirmation; the same as the host's hook limit.
    private let confirmationLimit: Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    /// `notificationCenter` is where memory warnings arrive; tests pass their own instead of the app's default center.
    /// `backgroundTasks` keeps the app awake for the background work; the app passes `UIKitBackgroundTasks`.
    /// `sleep` times `confirmationLimit`; tests pass one they fire by hand.
    init(
        coordinator: any ShellLifecycleCoordinator,
        modules: any ModuleLifecycleTarget,
        notificationCenter: NotificationCenter = .default,
        backgroundTasks: any BackgroundTaskRunning = NoBackgroundTasks(),
        confirmationLimit: Duration = .seconds(5),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.coordinator = coordinator
        self.modules = modules
        self.backgroundTasks = backgroundTasks
        self.confirmationLimit = confirmationLimit
        self.sleep = sleep
        center = notificationCenter
        // UIKit posts it on the main thread; the hop keeps this correct if a test or a framework posts from elsewhere.
        memoryWarningObserver = notificationCenter.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.didReceiveMemoryWarning() }
        }
    }

    isolated deinit {
        if let memoryWarningObserver { center.removeObserver(memoryWarningObserver) }
    }

    func scenePhaseChanged(to phase: ScenePhase) {
        switch phase {
        case .background:
            let tellModules = !inBackground
            inBackground = true
            // Confirming starts at once, as before ISA-58, never queued behind an earlier delivery; only telling the
            // modules waits, for the confirmation and for that earlier delivery.
            let modules = modules
            let confirming = Task { await modules.confirmRunningModules() }
            let limit = confirmationLimit
            let sleep = sleep
            let telling = chain { modules in
                // Bounded, and released by iOS's expiry (which cancels this task), so a confirmation that never
                // finishes can't hold every later delivery behind it. Past the limit the modules are told anyway.
                await Self.wait(for: confirming, atMost: limit, sleep: sleep)
                // Once iOS's time ran out, the modules aren't told: they'd be suspended mid-hook.
                guard tellModules, !Task.isCancelled else { return }
                await modules.deliver(.didEnterBackground)
            }
            keepAppAwake(until: telling)
            coordinator.didEnterBackground()
        case .active:
            coordinator.willEnterForeground()
            guard inBackground else { return }
            inBackground = false
            chain { modules in await modules.deliver(.willEnterForeground) }
        default:
            break
        }
    }

    private func didReceiveMemoryWarning() {
        let modules = modules
        memoryDelivery = Task { await modules.deliver(.didReceiveMemoryWarning) }
    }

    @discardableResult
    private func chain(_ work: @escaping (any ModuleLifecycleTarget) async -> Void) -> Task<Void, Never> {
        let previous = sceneDelivery
        let modules = modules
        let task = Task {
            await previous?.value
            await work(modules)
        }
        sceneDelivery = task
        return task
    }

    /// One iOS background task per trip to the background, begun before any of its work runs and ended exactly once:
    /// when the modules' hooks are done (after the confirmation, or after its limit), or at iOS's expiry, whichever comes
    /// first. The expiry also cancels the delivery, so a hook still running sees cancellation and one not yet started
    /// never runs. Each background has its own task, so a second one before the first finished can't end (or leak) the
    /// other's.
    private func keepAppAwake(until telling: Task<Void, Never>) {
        let ending = BackgroundTaskEnding(runner: backgroundTasks)
        ending.token = backgroundTasks.begin(name: "Save module state") {
            telling.cancel()
            ending.end()
        }
        let previous = backgroundTaskEnds
        backgroundTaskEnds = Task {
            await telling.value
            ending.end()
            await previous?.value
        }
    }

    /// Returns when `task` finishes, `limit` passes, or the caller is cancelled, whichever comes first. `task` keeps
    /// running afterwards.
    private static func wait(for task: Task<Void, Never>, atMost limit: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) async {
        let timer = Task { try await sleep(limit) }
        Task {
            await task.value
            timer.cancel()
        }
        _ = await withTaskCancellationHandler {
            await timer.result
        } onCancel: {
            timer.cancel()
        }
    }

    /// Waits for every delivery started so far, for tests.
    func settled() async {
        await sceneDelivery?.value
        await memoryDelivery?.value
        await backgroundTaskEnds?.value
    }
}
