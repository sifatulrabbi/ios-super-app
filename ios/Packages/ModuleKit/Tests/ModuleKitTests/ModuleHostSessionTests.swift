import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// Module sessions: what Recents lists, how opening and closing work, and what a module's run may change.
@MainActor struct ModuleHostSessionTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), sleep: timer.sleep)
    }

    private func readyHost(_ ids: [String] = ["dev.one"], workspace: FakeWorkspace? = nil) async throws -> (ModuleHost, FakeWorkspace) {
        let host = try host(ids.map { .scripted(id: $0, name: $0, log: log) })
        let workspace = workspace ?? FakeWorkspace(enabled: Set(ids))
        await host.start(in: workspace)
        await eventually { host.tiles.count == ids.count && host.tiles.allSatisfy { $0.health == .ready } }
        return (host, workspace)
    }

    @Test func openingAModuleCreatesItsSessionAndListsItInRecents() async throws {
        let (host, _) = try await readyHost()
        let id = ModuleID("dev.one")
        #expect(host.recents.isEmpty)

        await host.open(id)

        #expect(host.openModule == id)
        let session = try #require(host.session(for: id))
        #expect(host.recents.map(\.id) == [session.id])
    }

    @Test func reopeningReusesTheSameSession() async throws {
        let (host, _) = try await readyHost()
        let id = ModuleID("dev.one")
        await host.open(id)
        let first = host.session(for: id)
        host.closeScreen()

        await host.open(id)

        #expect(host.session(for: id) == first)
        #expect(host.recents.count == 1)
    }

    @Test func recentsListsTheMostRecentlyUsedFirst() async throws {
        let (host, _) = try await readyHost(["dev.alpha", "dev.beta"])
        await host.open(ModuleID("dev.alpha"))
        await host.open(ModuleID("dev.beta"))
        await host.open(ModuleID("dev.alpha"))

        #expect(host.recents.map(\.moduleID.rawValue) == ["dev.alpha", "dev.beta"])
    }

    @Test func closingASessionRemovesItFromRecentsAndKeepsTheModuleRunning() async throws {
        let (host, _) = try await readyHost()
        let id = ModuleID("dev.one")
        await host.open(id)
        let session = try #require(host.session(for: id))

        await host.closeSession(session.id)

        #expect(host.recents.isEmpty)
        #expect(host.openModule == nil, "Its screen closes")
        #expect(host.health(id) == .ready)
        #expect(host.isEnabled(id))
        #expect(log.stopped("dev.one") == 0)
    }

    @Test func disablingAModuleClosesItsSession() async throws {
        let (host, workspace) = try await readyHost()
        await host.open(ModuleID("dev.one"))

        try await host.setEnabled(false, for: ModuleID("dev.one"))

        #expect(host.recents.isEmpty)
        #expect(workspace.sessionStore.openCount == 0)
    }

    @Test func recentsComeBackFromTheStoreAfterARestart() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        let (first, _) = try await readyHost(workspace: workspace)
        await first.open(ModuleID("dev.one"))
        let session = first.session(for: ModuleID("dev.one"))
        await first.stopAll()

        let (second, _) = try await readyHost(workspace: workspace)

        #expect(second.recents.map(\.id) == [session?.id].compactMap { $0 })
        #expect(second.openModule == nil, "Restore lists sessions; it doesn't open a screen by itself")
    }

    @Test func recentsOnlyListSessionsOfEnabledModules() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        // Seeded before start, so the restore read finds a session of a module that is not enabled.
        _ = try await workspace.sessionStore.openOrReuse(for: ModuleID("dev.two"))
        _ = try await workspace.sessionStore.openOrReuse(for: ModuleID("dev.one"))

        let host = try host([.scripted(id: "dev.one", name: "One", log: log), .scripted(id: "dev.two", name: "Two", log: log)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }

        #expect(host.recents.map(\.moduleID.rawValue) == ["dev.one"])
    }

    @Test func activityTitlesReachTheStoreAndRepeatedTitlesAreNotRewritten() async throws {
        let (host, workspace) = try await readyHost()
        await host.open(ModuleID("dev.one"))
        let shell = try #require(log.context("dev.one")).shell

        shell.setActivityTitle("Count: 1")
        shell.setActivityTitle("Count: 1")
        await eventually { workspace.sessionStore.storedTitle(for: ModuleID("dev.one")) == "Count: 1" }
        try await Task.sleep(for: .milliseconds(20))

        #expect(workspace.sessionStore.titleWriteCount == 1)
    }

    /// ISA-75, found by the Browser's relaunch UI test: a title set while an earlier one was still being written was kept
    /// in memory and shown in Recents, but never written, so a relaunch brought back the earlier title (the page's host
    /// instead of its title).
    @Test(.timeLimit(.minutes(1))) func aTitleSetWhileAnotherIsBeingWrittenIsWrittenToo() async throws {
        let (host, workspace) = try await readyHost()
        await host.open(ModuleID("dev.one"))
        let shell = try #require(log.context("dev.one")).shell
        let gate = Gate()
        workspace.sessionStore.holdNextTitleWrite(until: gate)

        shell.setActivityTitle("127.0.0.1")
        await eventually { workspace.sessionStore.titleWriteCount == 1 }
        shell.setActivityTitle("Page two")
        gate.open()
        await eventually { workspace.sessionStore.storedTitle(for: ModuleID("dev.one")) == "Page two" }

        #expect(workspace.sessionStore.storedTitle(for: ModuleID("dev.one")) == "Page two")
        #expect(host.recents.first?.activityTitle == "Page two")
    }

    /// The title writer runs in the shell's session chain. A page whose title keeps changing must not keep it there: a
    /// session operation queued behind a title write runs once that write is done, before titles set meanwhile, which are
    /// written after it.
    @Test(.timeLimit(.minutes(1))) func titlesThatKeepArrivingDontHoldBackASessionOperationQueuedBehindTheirWrite() async throws {
        let (host, workspace) = try await readyHost()
        await host.open(ModuleID("dev.one"))
        let session = try #require(host.session(for: ModuleID("dev.one")))
        let shell = try #require(log.context("dev.one")).shell
        let first = Gate()
        workspace.sessionStore.holdNextTitleWrite(until: first)
        shell.setActivityTitle("one")
        await eventually { workspace.sessionStore.titleWriteCount == 1 }

        var closed = false
        let closing = Task {
            await host.closeSession(session.id)
            closed = true
        }
        shell.setActivityTitle("two") // waits while "one" is written
        let second = Gate()
        workspace.sessionStore.holdNextTitleWrite(until: second)
        first.open()
        await eventually { closed }

        #expect(closed, "The close ran after the first write, not behind the titles set meanwhile")
        #expect(host.recents.isEmpty)
        second.open()
        await closing.value
    }

    @Test func titlesQueuedBeforeStopAllAreDropped() async throws {
        let (host, workspace) = try await readyHost()
        await host.open(ModuleID("dev.one"))
        let shell = try #require(log.context("dev.one")).shell

        shell.setActivityTitle("late")
        await host.stopAll()
        try await Task.sleep(for: .milliseconds(20))

        #expect(workspace.sessionStore.storedTitle(for: ModuleID("dev.one")) == nil)
    }

    @Test func stopAllClearsRecentsTheOpenScreenAndFullScreen() async throws {
        let (host, _) = try await readyHost()
        await host.open(ModuleID("dev.one"))
        try #require(log.context("dev.one")).shell.requestFullScreen(true)
        #expect(host.isFullScreen)

        let stopping = Task { await host.stopAll() }
        timer.fire()
        await stopping.value

        #expect(host.recents.isEmpty)
        #expect(host.openModule == nil)
        #expect(!host.isFullScreen)
    }

    @Test func aFailedRestoreReadSaysSoAndOpeningStillWorks() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        workspace.sessionStore.setFailing(true)
        let (host, _) = try await readyHost(workspace: workspace)
        #expect(host.recents.isEmpty)
        #expect(host.sessionProblem != nil)

        workspace.sessionStore.setFailing(false)
        await host.open(ModuleID("dev.one"))

        #expect(host.openModule == ModuleID("dev.one"))
        #expect(host.sessionProblem == nil, "A later success clears the problem")
    }

    @Test func aCloseThatCannotBeSavedKeepsTheSessionAndSaysSo() async throws {
        let (host, workspace) = try await readyHost()
        await host.open(ModuleID("dev.one"))
        let session = try #require(host.session(for: ModuleID("dev.one")))
        workspace.sessionStore.setFailing(true)

        await host.closeSession(session.id)

        #expect(host.recents.map(\.id) == [session.id])
        #expect(host.sessionProblem != nil)
    }

    @Test func openingAModuleThatIsNotReadySaysSo() async throws {
        let attempts = Mutex(0)
        let host = try host([.scripted(id: "dev.broken", name: "Broken", log: log) { attempts.withLock { $0 += 1; return $0 } < 99 ? .fail : .succeed }])
        await host.start(in: FakeWorkspace(enabled: ["dev.broken"]))
        await eventually { if case .failed = host.health(ModuleID("dev.broken")) { true } else { false } }

        await host.open(ModuleID("dev.broken"))

        #expect(host.openModule == nil)
        #expect(host.sessionProblem == "That module isn't ready yet.")
    }

    @Test func switchingTheOpenModuleEndsFullScreen() async throws {
        let (host, _) = try await readyHost(["dev.alpha", "dev.beta"])
        await host.open(ModuleID("dev.alpha"))
        try #require(log.context("dev.alpha")).shell.requestFullScreen(true)
        #expect(host.isFullScreen)

        await host.open(ModuleID("dev.beta"))

        #expect(!host.isFullScreen)
    }

    @Test func openingIsIgnoredUnlessTheModuleIsReady() async throws {
        let gate = Gate()
        let host = try host([.scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(gate) }])
        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))

        await host.open(ModuleID("dev.slow"))

        #expect(host.openModule == nil)
        #expect(host.recents.isEmpty)
        gate.open()
    }

    @Test func aModuleSetsItsActivityTitleForRecents() async throws {
        let (host, _) = try await readyHost()
        let id = ModuleID("dev.one")
        await host.open(id)

        try #require(log.context("dev.one")).shell.setActivityTitle("Counting sheep")

        await eventually { host.recents.first?.activityTitle == "Counting sheep" }
    }

    @Test func aClosedRunCannotChangeTheActivityTitleOrAskForFullScreen() async throws {
        let attempts = Mutex(0)
        let host = try host([.scripted(id: "dev.flaky", name: "Flaky", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .fail : .succeed
        }])
        let id = ModuleID("dev.flaky")
        await host.start(in: FakeWorkspace(enabled: ["dev.flaky"]))
        await eventually { host.health(id) == .failed(ModuleFailure(.startupFailed)) }
        let oldShell = try #require(log.context("dev.flaky")).shell
        host.retry(id)
        await eventually { host.health(id) == .ready }
        await host.open(id)

        oldShell.setActivityTitle("stale")
        oldShell.requestFullScreen(true)
        try await Task.sleep(for: .milliseconds(20))

        #expect(host.recents.first?.activityTitle == nil)
        #expect(!host.isFullScreen)
    }

    @Test func fullScreenIsOnlyForTheOpenModuleAndEndsWhenItCloses() async throws {
        let (host, _) = try await readyHost()
        let id = ModuleID("dev.one")
        let shell = try #require(log.context("dev.one")).shell

        shell.requestFullScreen(true)
        #expect(!host.isFullScreen, "Not open, so no full screen")

        await host.open(id)
        shell.requestFullScreen(true)
        #expect(host.isFullScreen)

        host.exitFullScreen()
        #expect(!host.isFullScreen, "The shell can always take its controls back")

        shell.requestFullScreen(true)
        host.closeScreen()
        #expect(!host.isFullScreen)
    }

    /// ISA-67: a module reads full screen from the shell rather than keeping a copy that the shell's own changes leave stale.
    @Test func aModuleReadsFullScreenForItsOwnOpenScreenOnly() async throws {
        let (host, _) = try await readyHost(["dev.alpha", "dev.beta"])
        let alpha = try #require(log.context("dev.alpha")).shell
        let beta = try #require(log.context("dev.beta")).shell
        await host.open(ModuleID("dev.alpha"))
        alpha.requestFullScreen(true)

        #expect(alpha.isFullScreen)
        #expect(!beta.isFullScreen, "Full screen belongs to the open module")

        host.exitFullScreen()
        #expect(!alpha.isFullScreen)

        alpha.requestFullScreen(true)
        await host.open(ModuleID("dev.beta"))
        #expect(!alpha.isFullScreen)
        #expect(!beta.isFullScreen)
    }

    /// An instance from a failed run never sees the full screen its successor asked for.
    @Test(.timeLimit(.minutes(1))) func aClosedRunReadsNoFullScreen() async throws {
        let attempts = Mutex(0)
        let host = try host([.scripted(id: "dev.flaky", name: "Flaky", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .fail : .succeed
        }])
        let id = ModuleID("dev.flaky")
        await host.start(in: FakeWorkspace(enabled: ["dev.flaky"]))
        await eventually { host.health(id) == .failed(ModuleFailure(.startupFailed)) }
        let oldShell = try #require(log.context("dev.flaky")).shell
        host.retry(id)
        await eventually { host.health(id) == .ready }
        await host.open(id)
        let newShell = try #require(log.context("dev.flaky")).shell

        newShell.requestFullScreen(true)

        #expect(host.isFullScreen)
        #expect(newShell.isFullScreen)
        #expect(!oldShell.isFullScreen)
    }

    @Test func aSessionStoreFailureLeavesTheModuleClosedAndReportsNothingOpen() async throws {
        let (host, workspace) = try await readyHost()
        workspace.sessionStore.setFailing(true)

        await host.open(ModuleID("dev.one"))

        #expect(host.openModule == nil)
        #expect(host.sessionProblem != nil)
    }

    // MARK: A late open across a lock and an unlock

    /// Calls `open` while the first workspace still shows, behind a lock (`stopAll`) and an unlock (`start(in:)` of
    /// `next`) queued ahead of it. `next`'s Recents restore is held until its module is ready again, so the open meets a
    /// ready module and only the account check decides. Returns whether it opened.
    private func openQueuedBehindALockAndAnUnlock(of next: FakeWorkspace) async throws -> (ModuleHost, Bool) {
        let id = ModuleID("dev.one")
        let (host, _) = try await readyHost()
        let restore = Gate()
        let unlocked = HeldRestoreWorkspace(next, restore: restore)
        // Same-priority main-actor tasks start in the order they were made: each queues its step in the host's session
        // chain before the next one runs, and the open reads the still-open first workspace before the lock runs.
        let lock = Task { await host.stopAll() }
        let unlock = Task { await host.start(in: unlocked) }
        let opening = Task { await host.open(id) }
        // The unlock is held in its Recents restore; its module starts meanwhile.
        await eventually { log.made("dev.one") == 2 && host.account == next.account && host.health(id) == .ready }
        restore.open()
        await lock.value
        await unlock.value
        return (host, await opening.value)
    }

    /// ISA-62: `open`'s doc comment promises it opens in the account that was open when it was called. A lock and an
    /// unlock of the SAME account queued ahead of it leave that account open, so it still opens. This is why its checks
    /// compare accounts and are not a generation token that every lock would advance.
    @Test(.timeLimit(.minutes(1))) func aLateOpenStillOpensAfterALockAndAnUnlockOfTheSameAccount() async throws {
        let sameAccount = FakeWorkspace(enabled: ["dev.one"])

        let (host, opened) = try await openQueuedBehindALockAndAnUnlock(of: sameAccount)

        #expect(opened)
        #expect(host.openModule == ModuleID("dev.one"))
        #expect(host.account == sameAccount.account)
    }

    /// The other half of the same promise: a lock and an unlock of ANOTHER account queued ahead of a late open win, and
    /// the open leaves that account's Home alone.
    @Test(.timeLimit(.minutes(1))) func aLateOpenDoesNotOpenAfterALockAndAnUnlockOfAnotherAccount() async throws {
        let otherAccount = FakeWorkspace(enabled: ["dev.one"], account: AccountContext(workosUserID: "user_02", workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ"))

        let (host, opened) = try await openQueuedBehindALockAndAnUnlock(of: otherAccount)

        #expect(!opened)
        #expect(host.openModule == nil)
        #expect(host.recents.isEmpty)
        #expect(otherAccount.sessionStore.openCount == 0)
    }
}

/// A `FakeWorkspace` whose Recents restore (`openSessions()`) waits for a gate, so a test can hold an unlock's
/// `start(in:)` in the session chain while its modules start.
private final class HeldRestoreWorkspace: ModuleWorkspace {
    private let inner: FakeWorkspace
    private let store: HeldRestoreStore

    init(_ inner: FakeWorkspace, restore: Gate) {
        self.inner = inner
        store = HeldRestoreStore(inner: inner.sessionStore, restore: restore)
    }

    var account: AccountContext { inner.account }
    var sessions: any ModuleSessionStore { store }
    var notificationInbox: (any NotificationInbox)? { inner.notificationInbox }
    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { try await inner.enabledModules(among: descriptors) }
    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { try await inner.storageRoot(for: descriptor) }
    func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { inner.settingsStorage(for: descriptor) }
    func setEnabled(_ enabled: Bool, for id: ModuleID) async throws { try await inner.setEnabled(enabled, for: id) }
    func clearData(for descriptor: ModuleDescriptor) async throws { try await inner.clearData(for: descriptor) }
}

private final class HeldRestoreStore: ModuleSessionStore {
    private let inner: MemorySessionStore
    private let restore: Gate

    init(inner: MemorySessionStore, restore: Gate) {
        self.inner = inner
        self.restore = restore
    }

    func openSessions() async throws -> [ModuleSessionRecord] {
        await restore.waitIgnoringCancellation()
        return try await inner.openSessions()
    }

    func openOrReuse(for moduleID: ModuleID) async throws -> ModuleSessionRecord { try await inner.openOrReuse(for: moduleID) }
    func close(_ sessionID: String) async throws { try await inner.close(sessionID) }
    func setActivityTitle(_ title: String?, for sessionID: String) async throws { try await inner.setActivityTitle(title, for: sessionID) }
}
