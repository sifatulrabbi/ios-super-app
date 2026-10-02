import Foundation
import SwiftUI
import Testing
import UIKit
import ModuleHost
@testable import iossuperapp

/// ISA-58: what the app does with scene phases and memory warnings, and in which order, with the coordinator and the
/// modules faked and memory warnings posted on a private notification center instead of the app's.
@MainActor struct AppLifecycleTests {
    @Test(.timeLimit(.minutes(1))) func aBackgroundStartsTheLockClockThenConfirmsThenTellsTheModules() async {
        let calls = CallLog()
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: RecordingModules(calls), notificationCenter: NotificationCenter())

        lifecycle.scenePhaseChanged(to: .background)
        #expect(calls.entries == ["coordinator.background"], "The coordinator's part happens at once")
        await lifecycle.settled()

        #expect(calls.entries == ["coordinator.background", "confirm", "modules.didEnterBackground"])
    }

    /// The lock decision and the session check stay first and synchronous; the modules hear the return after them.
    @Test(.timeLimit(.minutes(1))) func aReturnDecidesTheLockBeforeTheModulesHear() async {
        let calls = CallLog()
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: RecordingModules(calls), notificationCenter: NotificationCenter())
        lifecycle.scenePhaseChanged(to: .background)
        await lifecycle.settled()
        calls.entries = []

        lifecycle.scenePhaseChanged(to: .inactive)
        lifecycle.scenePhaseChanged(to: .active)
        #expect(calls.entries == ["coordinator.foreground"])
        await lifecycle.settled()

        #expect(calls.entries == ["coordinator.foreground", "modules.willEnterForeground"])
    }

    /// `.active` after a brief `.inactive` (Control Center, a system alert) is no return from the background.
    @Test(.timeLimit(.minutes(1))) func activeWithoutABackgroundTellsOnlyTheCoordinator() async {
        let calls = CallLog()
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: RecordingModules(calls), notificationCenter: NotificationCenter())

        lifecycle.scenePhaseChanged(to: .inactive)
        lifecycle.scenePhaseChanged(to: .active)
        await lifecycle.settled()

        #expect(calls.entries == ["coordinator.foreground"])
    }

    /// A second background before any return still reaches the coordinator and confirms again, as before ISA-58, but
    /// the modules hear the trip once.
    @Test(.timeLimit(.minutes(1))) func aRepeatedBackgroundTellsTheModulesOnce() async {
        let calls = CallLog()
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: RecordingModules(calls), notificationCenter: NotificationCenter())

        lifecycle.scenePhaseChanged(to: .background)
        lifecycle.scenePhaseChanged(to: .background)
        await lifecycle.settled()

        #expect(calls.entries.filter { $0 == "modules.didEnterBackground" }.count == 1)
        #expect(calls.entries.filter { $0 == "confirm" }.count == 2)
        #expect(calls.entries.filter { $0 == "coordinator.background" }.count == 2)
    }

    /// A slow confirmation can't let the return overtake the background: deliveries are chained.
    @Test(.timeLimit(.minutes(1))) func theModulesHearABackgroundBeforeTheReturnEvenWhenConfirmingIsSlow() async {
        let calls = CallLog()
        let modules = RecordingModules(calls)
        let release = AsyncLatch()
        modules.holdConfirm(until: release)
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: modules, notificationCenter: NotificationCenter())

        lifecycle.scenePhaseChanged(to: .background)
        lifecycle.scenePhaseChanged(to: .active)
        await Task.yield()
        #expect(!calls.entries.contains("modules.willEnterForeground"))
        release.open()
        await lifecycle.settled()

        #expect(calls.entries.filter { $0.hasPrefix("modules.") } == ["modules.didEnterBackground", "modules.willEnterForeground"])
    }

    /// Found in review: confirming used to queue behind the previous delivery, which may take the host's whole limit, so a
    /// quick return and second background left it waiting. It starts at once again, as it did before ISA-58.
    @Test(.timeLimit(.minutes(1))) func confirmingNeverWaitsForAnEarlierDelivery() async {
        let calls = CallLog()
        let modules = RecordingModules(calls)
        let release = AsyncLatch()
        modules.holdDeliveries(until: release)
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: modules, notificationCenter: NotificationCenter())
        lifecycle.scenePhaseChanged(to: .background)
        await waitUntil { calls.entries.contains("modules.didEnterBackground") }
        lifecycle.scenePhaseChanged(to: .active)

        lifecycle.scenePhaseChanged(to: .background)
        await waitUntil { calls.entries.filter { $0 == "confirm" }.count == 2 }

        #expect(!calls.entries.contains("modules.willEnterForeground"), "The return still waits its turn")
        release.open()
        await lifecycle.settled()
        #expect(calls.entries.filter { $0.hasPrefix("modules.") } == ["modules.didEnterBackground", "modules.willEnterForeground", "modules.didEnterBackground"])
    }

    // MARK: iOS background time

    /// One background task covers both the confirmation and the modules' background hooks, begun before either runs and
    /// ended once both are done.
    @Test(.timeLimit(.minutes(1))) func aBackgroundRunsItsWorkInsideOneBackgroundTask() async {
        let calls = CallLog()
        let tasks = FakeBackgroundTasks(calls)
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: RecordingModules(calls), notificationCenter: NotificationCenter(), backgroundTasks: tasks)

        lifecycle.scenePhaseChanged(to: .background)
        #expect(tasks.begun.count == 1, "Begun at once")
        #expect(tasks.ended.isEmpty)
        await lifecycle.settled()

        #expect(tasks.ended == tasks.begun)
        #expect(calls.entries.firstIndex(of: "task.begin") ?? 99 < calls.entries.firstIndex(of: "confirm") ?? -1)
        #expect(calls.entries.last == "task.end", "Ended after the modules heard: \(calls.entries)")
    }

    /// The return doesn't take a background task: there's nothing to keep the app awake for.
    @Test(.timeLimit(.minutes(1))) func aReturnTakesNoBackgroundTask() async {
        let calls = CallLog()
        let tasks = FakeBackgroundTasks(calls)
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: RecordingModules(calls), notificationCenter: NotificationCenter(), backgroundTasks: tasks)
        lifecycle.scenePhaseChanged(to: .background)
        await lifecycle.settled()

        lifecycle.scenePhaseChanged(to: .active)
        await lifecycle.settled()

        #expect(tasks.begun.count == 1)
        #expect(tasks.ended == tasks.begun)
    }

    /// iOS's time runs out while a hook still runs: the task ends right away, the hook sees cancellation, and its later
    /// return doesn't end the task a second time.
    @Test(.timeLimit(.minutes(1))) func anExpiryEndsTheTaskAtOnceAndCancelsTheDelivery() async {
        let calls = CallLog()
        let tasks = FakeBackgroundTasks(calls)
        let modules = RecordingModules(calls)
        let release = AsyncLatch()
        modules.holdDeliveries(until: release)
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: modules, notificationCenter: NotificationCenter(), backgroundTasks: tasks)
        lifecycle.scenePhaseChanged(to: .background)
        await waitUntil { calls.entries.contains("modules.didEnterBackground") }

        tasks.expireAll()
        #expect(tasks.ended == tasks.begun, "Ended in the expiry handler itself")
        release.open()
        await lifecycle.settled()

        #expect(calls.entries.contains("delivery.cancelled"))
        #expect(tasks.ended.count == 1, "Ended exactly once")
    }

    /// An expiry before confirming finished: the task ends at once, and the modules are never told once time is up.
    @Test(.timeLimit(.minutes(1))) func anExpiryBeforeTheDeliveryStartsMeansItNeverStarts() async {
        let calls = CallLog()
        let tasks = FakeBackgroundTasks(calls)
        let modules = RecordingModules(calls)
        let release = AsyncLatch()
        modules.holdConfirm(until: release)
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: modules, notificationCenter: NotificationCenter(), backgroundTasks: tasks)
        lifecycle.scenePhaseChanged(to: .background)

        tasks.expireAll()
        release.open()
        await lifecycle.settled()

        #expect(tasks.ended == tasks.begun)
        #expect(tasks.ended.count == 1)
        #expect(!calls.entries.contains("modules.didEnterBackground"))
    }

    /// A second background before the first one's work finished takes its own task; each ends exactly once, and an
    /// expiry that comes after a task ended does nothing.
    @Test(.timeLimit(.minutes(1))) func backToBackBackgroundsEachEndTheirOwnTaskOnce() async {
        let calls = CallLog()
        let tasks = FakeBackgroundTasks(calls)
        let modules = RecordingModules(calls)
        let release = AsyncLatch()
        modules.holdConfirm(until: release)
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: modules, notificationCenter: NotificationCenter(), backgroundTasks: tasks)

        lifecycle.scenePhaseChanged(to: .background)
        lifecycle.scenePhaseChanged(to: .background)
        #expect(tasks.begun.count == 2)
        #expect(tasks.ended.isEmpty)
        release.open()
        await lifecycle.settled()
        tasks.expireAll()

        #expect(tasks.ended.sorted() == tasks.begun.sorted())
        #expect(Set(tasks.ended).count == 2, "Each ended once: \(tasks.ended)")
    }

    /// iOS may refuse a background task; the work still runs, and nothing is ended.
    @Test(.timeLimit(.minutes(1))) func aRefusedBackgroundTaskStillRunsTheWork() async {
        let calls = CallLog()
        let tasks = FakeBackgroundTasks(calls)
        tasks.refuse = true
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: RecordingModules(calls), notificationCenter: NotificationCenter(), backgroundTasks: tasks)

        lifecycle.scenePhaseChanged(to: .background)
        await lifecycle.settled()

        #expect(calls.entries.contains("modules.didEnterBackground"))
        #expect(tasks.ended.isEmpty)
    }

    // MARK: A confirmation that never finishes

    /// Waiting for the confirmation is bounded: past the limit the modules are told anyway, the background task ends,
    /// and the next return isn't stuck behind it.
    @Test(.timeLimit(.minutes(1))) func aHungConfirmationDoesNotStallTheChainPastTheLimit() async {
        let calls = CallLog()
        let tasks = FakeBackgroundTasks(calls)
        let modules = RecordingModules(calls)
        let never = AsyncLatch()
        modules.holdConfirm(until: never)
        let sleeper = ManualSleeper()
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: modules, notificationCenter: NotificationCenter(), backgroundTasks: tasks, sleep: sleeper.sleep)

        lifecycle.scenePhaseChanged(to: .background)
        await waitUntil { sleeper.requested == [.seconds(5)] }
        #expect(!calls.entries.contains("modules.didEnterBackground"))
        sleeper.fire()
        lifecycle.scenePhaseChanged(to: .active)
        await lifecycle.settled()

        #expect(calls.entries.filter { $0.hasPrefix("modules.") } == ["modules.didEnterBackground", "modules.willEnterForeground"])
        #expect(tasks.ended == tasks.begun)
        never.open()
    }

    /// iOS's expiry releases the chain at once, with no wait for the limit, and the modules aren't told.
    @Test(.timeLimit(.minutes(1))) func anExpiryReleasesTheChainFromAHungConfirmation() async {
        let calls = CallLog()
        let tasks = FakeBackgroundTasks(calls)
        let modules = RecordingModules(calls)
        let never = AsyncLatch()
        modules.holdConfirm(until: never)
        let sleeper = ManualSleeper()
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: modules, notificationCenter: NotificationCenter(), backgroundTasks: tasks, sleep: sleeper.sleep)
        lifecycle.scenePhaseChanged(to: .background)
        await waitUntil { sleeper.requested.count == 1 }

        tasks.expireAll()
        lifecycle.scenePhaseChanged(to: .active)
        await lifecycle.settled()

        #expect(calls.entries.filter { $0.hasPrefix("modules.") } == ["modules.willEnterForeground"])
        #expect(tasks.ended == tasks.begun)
        never.open()
    }

    @Test(.timeLimit(.minutes(1))) func aMemoryWarningOnTheInjectedCenterReachesTheModules() async {
        let calls = CallLog()
        let center = NotificationCenter()
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: RecordingModules(calls), notificationCenter: center)

        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await waitUntil { calls.entries.contains("modules.didReceiveMemoryWarning") }
        await lifecycle.settled()

        #expect(calls.entries == ["modules.didReceiveMemoryWarning"], "Nothing else reacts to it")
    }

    /// A memory warning isn't queued behind a background delivery still waiting on a slow confirmation.
    @Test(.timeLimit(.minutes(1))) func aMemoryWarningDoesNotWaitForASlowBackgroundDelivery() async {
        let calls = CallLog()
        let modules = RecordingModules(calls)
        let release = AsyncLatch()
        modules.holdConfirm(until: release)
        let center = NotificationCenter()
        let lifecycle = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: modules, notificationCenter: center)
        lifecycle.scenePhaseChanged(to: .background)

        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        await waitUntil { calls.entries.contains("modules.didReceiveMemoryWarning") }

        #expect(!calls.entries.contains("modules.didEnterBackground"))
        release.open()
        await lifecycle.settled()
    }

    @Test(.timeLimit(.minutes(1))) func aReleasedLifecycleStopsListeningForMemoryWarnings() async {
        let calls = CallLog()
        let center = RemovalRecordingCenter()
        var lifecycle: AppLifecycle? = AppLifecycle(coordinator: RecordingCoordinator(calls), modules: RecordingModules(calls), notificationCenter: center)
        weak let released = lifecycle
        #expect(center.removals == 0)
        lifecycle = nil
        #expect(released == nil)

        // The observer's own weak capture would already keep a post from doing anything; the removal is what this pins.
        #expect(center.removals == 1)
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        for _ in 0..<20 { await Task.yield() }
        #expect(calls.entries.isEmpty)
    }

    /// Waits for a condition a detached hop sets, failing after a generous wall-clock limit.
    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Condition never became true", sourceLocation: sourceLocation)
    }
}

// MARK: Fakes

/// Every call, in order, from the coordinator and the modules alike.
@MainActor final class CallLog {
    var entries: [String] = []
}

@MainActor final class RecordingCoordinator: ShellLifecycleCoordinator {
    private let calls: CallLog
    init(_ calls: CallLog) { self.calls = calls }
    func didEnterBackground() { calls.entries.append("coordinator.background") }
    func willEnterForeground() { calls.entries.append("coordinator.foreground") }
}

@MainActor final class RecordingModules: ModuleLifecycleTarget {
    private let calls: CallLog
    private var confirmLatch: AsyncLatch?
    init(_ calls: CallLog) { self.calls = calls }

    /// The next confirmations wait for `latch` before they record.
    func holdConfirm(until latch: AsyncLatch) { confirmLatch = latch }

    func confirmRunningModules() async {
        await confirmLatch?.wait()
        calls.entries.append("confirm")
    }

    private var deliveryLatch: AsyncLatch?
    /// Every delivery records at once, then waits for `latch` before returning, like a hook running to the host's limit.
    func holdDeliveries(until latch: AsyncLatch) { deliveryLatch = latch }

    func deliver(_ event: AppLifecycleEvent) async {
        calls.entries.append("modules.\(event)")
        await deliveryLatch?.wait()
        if Task.isCancelled { calls.entries.append("delivery.cancelled") }
    }
}

/// iOS background tasks as a test drives them: what was begun and ended, and an expiry the test fires by hand.
@MainActor final class FakeBackgroundTasks: BackgroundTaskRunning {
    private let calls: CallLog
    private var next = 0
    private var expirations: [Int: @MainActor @Sendable () -> Void] = [:]
    private(set) var begun: [Int] = []
    private(set) var ended: [Int] = []
    /// Makes `begin` return nil, as iOS does when it won't grant the time.
    var refuse = false

    init(_ calls: CallLog) { self.calls = calls }

    func begin(name: String, expiration: @escaping @MainActor @Sendable () -> Void) -> BackgroundTaskToken? {
        guard !refuse else { return nil }
        next += 1
        begun.append(next)
        expirations[next] = expiration
        calls.entries.append("task.begin")
        return BackgroundTaskToken(rawValue: next)
    }

    func end(_ token: BackgroundTaskToken) {
        ended.append(token.rawValue)
        calls.entries.append("task.end")
    }

    /// Runs every expiry handler iOS would call, including for tasks already ended (a late expiry must do nothing).
    func expireAll() {
        for id in begun { expirations[id]?() }
    }
}

/// Stands in for `Task.sleep`: records each requested duration and ends every waiting sleep when the test fires it.
/// A cancelled sleep throws at once, as the real one does.
@MainActor final class ManualSleeper {
    private(set) var requested: [Duration] = []
    private var fired = false

    func fire() { fired = true }

    nonisolated var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in
            await self.record(duration)
            while await !self.fired { try await Task.sleep(for: .milliseconds(1)) }
        }
    }

    private func record(_ duration: Duration) { requested.append(duration) }
}

/// Counts observer removals, so a test can see the lifecycle stop listening.
final class RemovalRecordingCenter: NotificationCenter, @unchecked Sendable {
    private(set) var removals = 0
    override func removeObserver(_ observer: Any) {
        removals += 1
        super.removeObserver(observer)
    }
}

/// Opened once by the test; everything waiting on it resumes then.
@MainActor final class AsyncLatch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        let resumed = waiters
        waiters = []
        resumed.forEach { $0.resume() }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
