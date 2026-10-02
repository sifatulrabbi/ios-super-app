import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// The account's Notification Center on the real shell database.
struct ShellNotificationInboxTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let otherWorkspaceID = "01BX5ZZKBKACTAV9WEVGEMMVRZ"
    let fixture = ModuleDescriptor(id: ModuleID("dev.fixture"), displayName: "Fixture", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, settingsSchemaVersion: 1, enabledByDefault: true)

    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa24-\(UUID().uuidString)", isDirectory: true) }

    private func workspace(_ root: URL, accountID: String = "user_server", workspaceID: String = workspaceID, clock: @escaping @Sendable () -> Int64 = TickClock().now) async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
        _ = try await service.prepare(accountID: accountID)
        try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID, nowMilliseconds: clock)
    }

    @Test func entriesAreKeptNewestFirstWithTheirReadStateAcrossReopening() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try #require(try await workspace(root).notificationInbox)
        let first = try await inbox.add(ModuleNotification(title: "First", body: "a", destination: "x/1"), from: ModuleID("dev.fixture"))
        _ = try await inbox.add(ModuleNotification(title: "Second", body: "b"), from: ModuleID("dev.fixture"))
        try await inbox.setRead(true, id: first.id)

        let reopened = try #require(ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID).notificationInbox)
        let snapshot = try await reopened.snapshot(limit: 10)

        #expect(snapshot.entries.map(\.title) == ["Second", "First"])
        #expect(snapshot.entries.map(\.isRead) == [false, true])
        #expect(snapshot.entries.last?.destination == "x/1")
        #expect(snapshot.entries.last?.moduleID == ModuleID("dev.fixture"))
        #expect(snapshot.unreadCount == 1)
        #expect(ULID.isCanonical(first.id))
    }

    @Test func markingUnreadAndReadAgainNeverRemovesAnEntry() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try #require(try await workspace(root).notificationInbox)
        let entry = try await inbox.add(ModuleNotification(title: "One", body: ""), from: ModuleID("dev.fixture"))

        try await inbox.setRead(true, id: entry.id)
        try await inbox.setRead(false, id: entry.id)
        try await inbox.setRead(true, id: entry.id)

        let snapshot = try await inbox.snapshot(limit: 10)
        #expect(snapshot.entries.count == 1)
        #expect(snapshot.unreadCount == 0)
    }

    /// Found in the ISA-24 review: ULIDs aren't monotonic within a millisecond, so ordering by ID shuffled such posts.
    @Test func postsInTheSameMillisecondStayInTheOrderTheyWereMade() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await workspace(root)
        // IDs made within one millisecond carry no order; these go backwards on purpose, the worst case for an ID tie-break.
        let countdown = TickClock()
        let inbox = try #require(ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, nowMilliseconds: { 5_000 }, makeSessionID: {
            String(format: "01J00000000000000000000%03d", 999 - Int(countdown.now() - 1_000))
        }).notificationInbox)
        for index in 1...20 { _ = try await inbox.add(ModuleNotification(title: "N\(index)", body: ""), from: ModuleID("dev.fixture")) }

        #expect(try await inbox.snapshot(limit: 20).entries.map(\.title) == (1...20).reversed().map { "N\($0)" })
    }

    @Test func markingReadTwiceKeepsTheFirstReadTimeAndUnreadClearsIt() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try #require(try await workspace(root).notificationInbox)
        let entry = try await inbox.add(ModuleNotification(title: "One", body: ""), from: ModuleID("dev.fixture"))

        try await inbox.setRead(true, id: entry.id)
        let firstRead = try await inbox.snapshot(limit: 1).entries[0].readAtMilliseconds
        try await inbox.setRead(true, id: entry.id)
        #expect(try await inbox.snapshot(limit: 1).entries[0].readAtMilliseconds == firstRead)
        #expect(firstRead != nil)

        try await inbox.setRead(false, id: entry.id)
        #expect(try await inbox.snapshot(limit: 1).entries[0].readAtMilliseconds == nil)
    }

    @Test func markingAnUnknownEntryChangesNothing() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try #require(try await workspace(root).notificationInbox)
        _ = try await inbox.add(ModuleNotification(title: "One", body: ""), from: ModuleID("dev.fixture"))

        try await inbox.setRead(true, id: "01J0000000000000000000000Z")

        #expect(try await inbox.snapshot(limit: 10).unreadCount == 1)
    }

    @Test func eachAccountSeesOnlyItsOwnNotifications() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try #require(try await workspace(root).notificationInbox)
        let second = try #require(try await workspace(root, accountID: "user_other", workspaceID: Self.otherWorkspaceID).notificationInbox)

        _ = try await first.add(ModuleNotification(title: "Mine", body: ""), from: ModuleID("dev.fixture"))

        #expect(try await second.snapshot(limit: 10) == NotificationSnapshot(entries: [], unreadCount: 0))
        #expect(try await first.snapshot(limit: 10).unreadCount == 1)
    }

    @Test func theLimitCapsHowManyAreReturnedNotHowManyAreCounted() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try #require(try await workspace(root).notificationInbox)
        for index in 1...5 { _ = try await inbox.add(ModuleNotification(title: "N\(index)", body: ""), from: ModuleID("dev.fixture")) }

        let snapshot = try await inbox.snapshot(limit: 2)
        #expect(snapshot.entries.map(\.title) == ["N5", "N4"])
        #expect(snapshot.unreadCount == 5)
    }

    @Test func anInvalidEnvelopeIsRefusedByTheStoreToo() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try #require(try await workspace(root).notificationInbox)

        await #expect(throws: NotificationError.self) { try await inbox.add(ModuleNotification(title: "", body: ""), from: ModuleID("dev.fixture")) }
        #expect(try await inbox.snapshot(limit: 10).entries.isEmpty)
    }

    /// Spec: Clear Module Data preserves historical Notification Center entries.
    @Test func clearingTheModulesDataKeepsItsNotificationHistory() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let inbox = try #require(workspace.notificationInbox)
        _ = try await workspace.storageRoot(for: fixture)
        _ = try await inbox.add(ModuleNotification(title: "Kept", body: ""), from: fixture.id)

        try await workspace.clearData(for: fixture)

        #expect(try await inbox.snapshot(limit: 10).entries.map(\.title) == ["Kept"])
    }
}

/// A clock that moves one millisecond per reading, so creation order is unambiguous.
private final class TickClock: Sendable {
    private let value = Mutex<Int64>(1_000)
    var now: @Sendable () -> Int64 { { self.value.withLock { $0 += 1; return $0 } } }
}
