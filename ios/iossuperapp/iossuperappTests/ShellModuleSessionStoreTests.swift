import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// Module sessions live in the account's `shell.sqlite`, so Recents survives a restart.
struct ShellModuleSessionStoreTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let otherWorkspaceID = "01BX5ZZKBKACTAV9WEVGEMMVRZ"
    let fixture = ModuleID("dev.fixture")

    private func readyWorkspace(root: URL, accountID: String = "user_server", workspaceID: String = workspaceID, ids: [String] = ["01J0000000000000000000000A", "01J0000000000000000000000B"]) async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
        _ = try await service.prepare(accountID: accountID)
        try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        let clock = Counter(start: 1_000)
        let sessionIDs = Counter(start: -1)
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID, nowMilliseconds: { clock.next() }, makeSessionID: { ids[Int(sessionIDs.next()) % ids.count] })
    }

    private func newRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("isa20-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func openingCreatesOneSessionAndOpeningAgainReusesIt() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await readyWorkspace(root: root).sessions

        let first = try await store.openOrReuse(for: fixture)
        let again = try await store.openOrReuse(for: fixture)

        #expect(first.id == "01J0000000000000000000000A")
        #expect(again.id == first.id)
        #expect(again.lastActiveAtMilliseconds > first.lastActiveAtMilliseconds)
        #expect(try await store.openSessions().map(\.id) == [first.id])
        #expect(try await store.openOrReuse(for: ModuleID("dev.other")).id == "01J0000000000000000000000B", "Reusing a session used no new ID")
    }

    @Test func aClosedSessionLeavesTheOpenListAndTheNextOpenStartsAFreshOne() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await readyWorkspace(root: root).sessions
        let first = try await store.openOrReuse(for: fixture)

        try await store.close(first.id)

        #expect(try await store.openSessions().isEmpty)
        let next = try await store.openOrReuse(for: fixture)
        #expect(next.id != first.id)
        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")
        #expect(try SQL.strings(database, "SELECT session_id || ':' || state FROM module_sessions ORDER BY created_at_ms") == ["\(first.id):closed", "\(next.id):open"], "Closed sessions are kept, not deleted")
    }

    @Test func theActivityTitleIsSavedForTheOpenSession() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let session = try await workspace.sessions.openOrReuse(for: fixture)

        try await workspace.sessions.setActivityTitle("Count: 3", for: session.id)

        let reopened = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID)
        #expect(try await reopened.sessions.openSessions().first?.activityTitle == "Count: 3")
    }

    @Test func reusingASessionWorksEvenIfNewIDsCannotBeMade() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await readyWorkspace(root: root).sessions.openOrReuse(for: fixture)
        struct NoRandom: Error {}
        let broken = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, makeSessionID: { throw NoRandom() })

        #expect(try await broken.sessions.openOrReuse(for: fixture).id == "01J0000000000000000000000A")
        await #expect(throws: NoRandom.self) { try await broken.sessions.openOrReuse(for: ModuleID("dev.new")) }
    }

    @Test func closingAnUnknownSessionAndTitlingAClosedOneChangeNothing() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await readyWorkspace(root: root).sessions
        let session = try await store.openOrReuse(for: fixture)
        try await store.close(session.id)

        try await store.close("no-such-session")
        try await store.setActivityTitle("late", for: session.id)

        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")
        #expect(try SQL.strings(database, "SELECT COALESCE(activity_title, '-') FROM module_sessions") == ["-"], "A title that arrives after close is dropped")
    }

    @Test func realSessionIDsAreCanonicalULIDs() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await readyWorkspace(root: root)
        let real = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID)

        let id = try await real.sessions.openOrReuse(for: ModuleID("dev.real")).id

        #expect(ULID.isCanonical(id))
    }

    @Test func theDatabaseRefusesASecondOpenSessionForOneModule() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await readyWorkspace(root: root).sessions.openOrReuse(for: fixture)
        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")

        #expect(throws: SQL.Failure.self) {
            try SQL.exec(database, "INSERT INTO module_sessions (session_id, module_id, created_at_ms, last_active_at_ms, state) VALUES ('other', 'dev.fixture', 1, 1, 'open')")
        }
    }

    @Test func twoAccountsKeepSeparateSessions() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await readyWorkspace(root: root)
        let second = try await readyWorkspace(root: root, accountID: "user_other", workspaceID: Self.otherWorkspaceID)

        _ = try await first.sessions.openOrReuse(for: fixture)

        #expect(try await second.sessions.openSessions().isEmpty)
    }

    @Test func neverCreatesAMissingShellDatabase() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")
        try FileManager.default.removeItem(at: database)

        await #expect(throws: (any Error).self) { try await workspace.sessions.openOrReuse(for: fixture) }
        #expect(!FileManager.default.fileExists(atPath: database.path))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64
    init(start: Int64) { value = start }
    func next() -> Int64 { lock.withLock { value += 1; return value } }
}
