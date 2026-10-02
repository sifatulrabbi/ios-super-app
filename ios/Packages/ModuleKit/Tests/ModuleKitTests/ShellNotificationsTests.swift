import Foundation
import SwiftUI
import Synchronization
import Testing
import ModuleKit
@testable import ModuleHost

/// The envelope a module may post, and the shell's Notification Center as the host keeps it.
@MainActor struct ShellNotificationsTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), sleep: timer.sleep)
    }

    // MARK: Envelope

    @Test func anEnvelopeWithinTheLimitsIsValid() throws {
        try ModuleNotification(title: String(repeating: "t", count: 120), body: String(repeating: "b", count: 1_000), destination: String(repeating: "d", count: 256)).validate()
        try ModuleNotification(title: "Hi", body: "").validate()
    }

    @Test(arguments: [
        ModuleNotification(title: "", body: "b"),
        ModuleNotification(title: "   ", body: "b"),
        ModuleNotification(title: String(repeating: "t", count: 121), body: "b"),
        ModuleNotification(title: "t", body: String(repeating: "b", count: 1_001)),
        ModuleNotification(title: "t", body: "b", destination: ""),
        ModuleNotification(title: "t", body: "b", destination: String(repeating: "d", count: 257)),
    ])
    func anEnvelopeOutsideTheLimitsIsRejected(_ notification: ModuleNotification) {
        #expect(throws: NotificationError.self) { try notification.validate() }
    }

    // MARK: Posting through a run

    @Test func aRunningModulePostsIntoItsAccountsInboxUnderItsOwnID() async throws {
        let inbox = MemoryNotificationInbox()
        let context = ModuleContext.forTests(id: ModuleID("dev.one"), root: FileManager.default.temporaryDirectory, inbox: inbox)

        let id = try await context.notifications.post(ModuleNotification(title: "Done", body: "Export finished", destination: "exports/1"))

        #expect(inbox.records.map(\.id) == [id])
        #expect(inbox.records.first?.moduleID == ModuleID("dev.one"))
        #expect(inbox.records.first?.destination == "exports/1")
        #expect(inbox.records.first?.isRead == false)
    }

    @Test func aStoppedRunCannotPost() async throws {
        let inbox = MemoryNotificationInbox()
        let run = ModuleRun(moduleID: ModuleID("dev.one"))
        let context = ModuleContext.forTests(id: ModuleID("dev.one"), root: FileManager.default.temporaryDirectory, run: run, inbox: inbox)
        run.markClosed()

        await #expect(throws: NotificationError.runClosed) { try await context.notifications.post(ModuleNotification(title: "Late", body: "")) }
        #expect(inbox.records.isEmpty)
    }

    @Test func anInvalidEnvelopeIsNeverStored() async throws {
        let inbox = MemoryNotificationInbox()
        let context = ModuleContext.forTests(id: ModuleID("dev.one"), root: FileManager.default.temporaryDirectory, inbox: inbox)

        await #expect(throws: NotificationError.self) { try await context.notifications.post(ModuleNotification(title: "", body: "")) }
        #expect(inbox.records.isEmpty)
    }

    // MARK: The host's Notification Center

    @Test func aPostFromAHostedModuleUpdatesTheUnreadCountAndList() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.poster"])
        let poster = PosterModule.Box()
        let host = try host([PosterModule.entry(id: "dev.poster", box: poster)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.poster")) == .ready }
        #expect(host.notifications.unreadCount == 0)

        try await poster.post(ModuleNotification(title: "One", body: ""))
        try await poster.post(ModuleNotification(title: "Two", body: ""))

        await eventually { host.notifications.unreadCount == 2 }
        #expect(host.notifications.entries.map(\.title) == ["Two", "One"], "Newest first")
    }

    @Test func markingReadAndUnreadChangesTheCountButNeverRemovesAnEntry() async throws {
        let workspace = FakeWorkspace(enabled: [])
        _ = try await workspace.inbox.add(ModuleNotification(title: "One", body: ""), from: ModuleID("dev.a"))
        let two = try await workspace.inbox.add(ModuleNotification(title: "Two", body: ""), from: ModuleID("dev.a"))
        let host = try host([.scripted(id: "dev.a", name: "A", log: log)])
        await host.start(in: workspace)
        await eventually { host.notifications.unreadCount == 2 }

        await host.notifications.setRead(true, id: two.id)
        #expect(host.notifications.unreadCount == 1)
        #expect(host.notifications.entries.count == 2)
        #expect(host.notifications.entries.first?.isRead == true)

        await host.notifications.setRead(false, id: two.id)
        #expect(host.notifications.unreadCount == 2)
    }

    @Test func stopAllEmptiesTheCenterAndAnotherAccountSeesOnlyItsOwn() async throws {
        let first = FakeWorkspace(enabled: [])
        _ = try await first.inbox.add(ModuleNotification(title: "Mine", body: ""), from: ModuleID("dev.a"))
        let second = FakeWorkspace(enabled: [], account: AccountContext(workosUserID: "user_02", workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ"))
        let host = try host([.scripted(id: "dev.a", name: "A", log: log)])
        await host.start(in: first)
        await eventually { host.notifications.unreadCount == 1 }

        await host.stopAll()
        #expect(host.notifications.entries.isEmpty)
        #expect(host.notifications.unreadCount == 0)

        await host.start(in: second)
        await host.notifications.refreshing?.value
        #expect(host.notifications.entries.isEmpty, "The second workspace reads only its own inbox")
        #expect(host.notifications.problem == nil)
    }

    @Test func aModulesServiceIsRefusedOnceTheWorkspaceIsLocked() async throws {
        let first = FakeWorkspace(enabled: ["dev.poster"])
        let poster = PosterModule.Box()
        let host = try host([PosterModule.entry(id: "dev.poster", box: poster)])
        await host.start(in: first)
        await eventually { host.health(ModuleID("dev.poster")) == .ready }
        let service = try #require(poster.service)
        await host.stopAll()

        await #expect(throws: NotificationError.runClosed) { try await service.post(ModuleNotification(title: "Late", body: "")) }
        #expect(host.notifications.unreadCount == 0)
        #expect(first.inbox.records.isEmpty)
    }

    /// Two refreshes can overlap (a post while the screen marks one read). The older one must not overwrite the newer.
    @Test func aSlowOlderRefreshNeverOverwritesANewerOne() async throws {
        let workspace = FakeWorkspace(enabled: [])
        let held = Gate()
        workspace.inbox.holdNextRead(until: held)
        let host = try host([.scripted(id: "dev.a", name: "A", log: log)])
        await host.start(in: workspace)
        await eventually { workspace.inbox.heldReadStarted }
        // The first refresh has taken its empty snapshot and is held.
        let posted = try await workspace.inbox.add(ModuleNotification(title: "New", body: ""), from: ModuleID("dev.a"))
        await host.notifications.setRead(false, id: posted.id)
        #expect(host.notifications.entries.map(\.title) == ["New"])

        held.open()
        await host.notifications.refreshing?.value
        #expect(host.notifications.entries.map(\.title) == ["New"], "The held, older snapshot was dropped")
    }

    /// A read that fails after a newer refresh already succeeded must not show a problem the screen no longer has.
    @Test(.timeLimit(.minutes(1))) func aSlowOlderRefreshThatFailsLateShowsNoProblem() async throws {
        let workspace = FakeWorkspace(enabled: [])
        let held = Gate()
        workspace.inbox.holdNextRead(until: held, thenFail: true)
        let host = try host([.scripted(id: "dev.a", name: "A", log: log)])
        await host.start(in: workspace)
        await eventually { workspace.inbox.heldReadStarted }
        let posted = try await workspace.inbox.add(ModuleNotification(title: "New", body: ""), from: ModuleID("dev.a"))
        await host.notifications.setRead(false, id: posted.id)

        held.open()
        await host.notifications.refreshing?.value
        #expect(host.notifications.problem == nil, "The held, older failure was dropped")
        #expect(host.notifications.entries.map(\.title) == ["New"])
    }

    /// Locking while the first read is still out: that read finishes later, into a center that no longer has a workspace.
    @Test(.timeLimit(.minutes(1))) func aReadStillOutWhenTheWorkspaceIsLockedPublishesNothing() async throws {
        let workspace = FakeWorkspace(enabled: [])
        _ = try await workspace.inbox.add(ModuleNotification(title: "Mine", body: ""), from: ModuleID("dev.a"))
        let held = Gate()
        workspace.inbox.holdNextRead(until: held)
        let host = try host([.scripted(id: "dev.a", name: "A", log: log)])
        await host.start(in: workspace)
        await eventually { workspace.inbox.heldReadStarted }

        await host.stopAll()
        held.open()
        await host.notifications.refreshing?.value
        #expect(host.notifications.entries.isEmpty, "The read from before the lock was dropped")
        #expect(host.notifications.unreadCount == 0)
    }

    @Test func theUnreadCountCoversEntriesBeyondTheShownList() async throws {
        let workspace = FakeWorkspace(enabled: [])
        for index in 0...ShellNotifications.shownLimit { _ = try await workspace.inbox.add(ModuleNotification(title: "N\(index)", body: ""), from: ModuleID("dev.a")) }
        let host = try host([.scripted(id: "dev.a", name: "A", log: log)])
        await host.start(in: workspace)
        await host.notifications.refreshing?.value

        #expect(host.notifications.entries.count == ShellNotifications.shownLimit)
        #expect(host.notifications.unreadCount == ShellNotifications.shownLimit + 1)
    }

    @Test func aFailedPostReachesTheModuleAndChangesNothing() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.poster"])
        let poster = PosterModule.Box()
        let host = try host([PosterModule.entry(id: "dev.poster", box: poster)])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.poster")) == .ready }
        workspace.inbox.setFailing(true)

        await #expect(throws: ScriptError.self) { try await poster.post(ModuleNotification(title: "Lost", body: "")) }
        #expect(host.notifications.unreadCount == 0)
    }

    @Test func twoModulesPostsAreEachAttributedToTheirOwnModule() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.one", "dev.two"])
        let one = PosterModule.Box()
        let two = PosterModule.Box()
        let host = try host([PosterModule.entry(id: "dev.one", box: one), PosterModule.entry(id: "dev.two", box: two)])
        await host.start(in: workspace)
        await eventually { host.tiles.allSatisfy { $0.health == .ready } }

        try await one.post(ModuleNotification(title: "From one", body: ""))
        try await two.post(ModuleNotification(title: "From two", body: ""))

        await eventually { host.notifications.entries.count == 2 }
        #expect(Set(host.notifications.entries.map { "\($0.moduleID.rawValue):\($0.title)" }) == ["dev.one:From one", "dev.two:From two"])
    }

    @Test func aFailedReadStateChangeIsReported() async throws {
        let workspace = FakeWorkspace(enabled: [])
        let entry = try await workspace.inbox.add(ModuleNotification(title: "One", body: ""), from: ModuleID("dev.a"))
        let host = try host([.scripted(id: "dev.a", name: "A", log: log)])
        await host.start(in: workspace)
        await host.notifications.refreshing?.value
        workspace.inbox.setFailing(true)

        await host.notifications.setRead(true, id: entry.id)

        #expect(host.notifications.problem == "Could not update that notification.")
    }

    @Test func anUnreadableInboxIsReportedAndTheNextSuccessClearsIt() async throws {
        let workspace = FakeWorkspace(enabled: [])
        workspace.inbox.setFailing(true)
        let host = try host([.scripted(id: "dev.a", name: "A", log: log)])
        await host.start(in: workspace)
        await eventually { host.notifications.problem != nil }

        workspace.inbox.setFailing(false)
        _ = try await workspace.inbox.add(ModuleNotification(title: "Back", body: ""), from: ModuleID("dev.a"))
        let id = workspace.inbox.records[0].id
        await host.notifications.setRead(true, id: id)

        #expect(host.notifications.problem == nil)
        #expect(host.notifications.entries.map(\.title) == ["Back"])
    }
}

/// A module that keeps its notification service so a test can post as it.
private final class PosterModule: ShellModule {
    final class Box: @unchecked Sendable {
        private let lock = Mutex<(any ModuleNotificationService)?>(nil)
        var service: (any ModuleNotificationService)? { lock.withLock { $0 } }
        func set(_ service: any ModuleNotificationService) { lock.withLock { $0 = service } }
        func post(_ notification: ModuleNotification) async throws {
            guard let service else { throw ScriptError() }
            try await service.post(notification)
        }
    }

    static func entry(id: String, box: Box) -> ModuleEntry {
        let descriptor = ModuleDescriptor(id: ModuleID(id), displayName: "Poster", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
        return ModuleEntry(descriptor: descriptor) { context in
            box.set(context.notifications)
            return PosterModule()
        }
    }

    func start() async throws {}
    func stop() async {}
    @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(EmptyView()) }
}
