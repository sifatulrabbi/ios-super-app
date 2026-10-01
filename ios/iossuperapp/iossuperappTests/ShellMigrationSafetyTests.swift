import Foundation
import GRDB
import Testing
@testable import iossuperapp

/// Opening a workspace whose `shell.sqlite` has pending migrations: a checked backup first, no wipe on failure,
/// and the backup removed after the next good start.
struct ShellMigrationSafetyTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private func readyWorkspace(root: URL) async throws {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { Self.workspaceID }, nowMilliseconds: { 1_800_000_000_000 })
        _ = try await service.prepare(accountID: "user_server")
        try await service.createPIN(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
    }

    private func service(root: URL, extra: [(identifier: String, migrate: @Sendable (Database) throws -> Void)] = [], configureBackup: @escaping @Sendable (inout ShellDatabaseBackup) -> Void = { _ in }) -> LocalAccountSetupService {
        LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), nowMilliseconds: { 1_900_000_000_000 }, extraWorkspaceMigrations: extra, configureBackup: configureBackup)
    }

    private func paths(_ root: URL) -> (database: URL, backup: URL) {
        let folder = root.appendingPathComponent("Accounts/\(Self.workspaceID)")
        return (folder.appendingPathComponent("shell.sqlite"), folder.appendingPathComponent("shell.backup.sqlite"))
    }

    private func newRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("isa21-\(UUID().uuidString)", isDirectory: true)
    }

    private static let addNotes: (identifier: String, migrate: @Sendable (Database) throws -> Void) = ("test-v99-notes", { db in
        try db.execute(sql: "CREATE TABLE release_notes (text TEXT)")
    })

    private static let failing: (identifier: String, migrate: @Sendable (Database) throws -> Void) = ("test-v99-broken", { db in
        try db.execute(sql: "CREATE TABLE half_done (text TEXT)")
        struct Broken: Error {}
        throw Broken()
    })

    @Test func anUpToDateWorkspaceTakesNoBackup() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)

        try await service(root: root).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(!FileManager.default.fileExists(atPath: paths(root).backup.path))
    }

    @Test func aPendingMigrationRunsAfterACheckedBackupOfTheDatabaseBeforeIt() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        try SQL.exec(paths(root).database, "INSERT INTO module_state (module_id, enabled, updated_at_ms) VALUES ('dev.fixture', 0, 1)")

        try await service(root: root, extra: [Self.addNotes]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(try SQL.tables(paths(root).database).contains("release_notes"))
        #expect(try !SQL.tables(paths(root).backup).contains("release_notes"), "The backup is the database before the migration")
        #expect(try SQL.strings(paths(root).backup, "SELECT module_id FROM module_state") == ["dev.fixture"])
    }

    @Test func aFailingMigrationRollsBackKeepsTheBackupAndReportsIt() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)

        await #expect(throws: LocalSetupError.shellMigrationFailed) {
            try await service(root: root, extra: [Self.failing]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }

        #expect(try !SQL.tables(paths(root).database).contains("half_done"), "The failing step rolled back")
        #expect(FileManager.default.fileExists(atPath: paths(root).backup.path))
        #expect(try SQL.tables(paths(root).database).contains("workspace_metadata"), "Nothing was wiped")
    }

    @Test func noBackupMeansNoMigration() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)

        await #expect(throws: LocalSetupError.shellBackupFailed) {
            try await service(root: root, extra: [Self.addNotes]) { $0.availableCapacity = { _ in 0 } }
                .openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }

        #expect(try !SQL.tables(paths(root).database).contains("release_notes"))
    }

    @Test func theBackupIsRemovedByTheNextGoodStartAfterTheMigration() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        let upgraded = service(root: root, extra: [Self.addNotes])
        try await upgraded.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        #expect(FileManager.default.fileExists(atPath: paths(root).backup.path), "Kept through the start that migrated")

        try await upgraded.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(!FileManager.default.fileExists(atPath: paths(root).backup.path))
    }

    @Test func restorePutsTheLastGoodCopyBackForAReadyAccount() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        try await service(root: root, extra: [Self.addNotes]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        try await service(root: root).restoreShellBackup(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(try !SQL.tables(paths(root).database).contains("release_notes"))
        let folder = paths(root).database.deletingLastPathComponent()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains("shell.broken-1900000000000"))
    }

    @Test func restoreRefusesAnotherAccountsWorkspace() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)

        await #expect(throws: LocalSetupError.damagedWorkspace) {
            try await service(root: root).restoreShellBackup(accountID: "someone_else", workspaceID: Self.workspaceID)
        }
    }
}
