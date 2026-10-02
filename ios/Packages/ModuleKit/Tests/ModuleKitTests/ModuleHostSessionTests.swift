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

    @Test func aSessionStoreFailureLeavesTheModuleClosedAndReportsNothingOpen() async throws {
        let (host, workspace) = try await readyHost()
        workspace.sessionStore.setFailing(true)

        await host.open(ModuleID("dev.one"))

        #expect(host.openModule == nil)
        #expect(host.sessionProblem != nil)
    }
}
