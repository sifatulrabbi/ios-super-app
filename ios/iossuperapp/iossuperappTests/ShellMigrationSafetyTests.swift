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

    private static let addMore: (identifier: String, migrate: @Sendable (Database) throws -> Void) = ("test-v100-more", { db in
        try db.execute(sql: "CREATE TABLE more_notes (text TEXT)")
    })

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

    /// Decided after the ISA-21 data-safety review: no automatic "good start" retires the backup, because a crash loop on
    /// the migrated schema is exactly when it is needed. It stays until a later release's migration replaces it.
    @Test func theBackupStaysUntilTheNextReleaseReplacesItWithACopyOfTheMigratedDatabase() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        let firstRelease = service(root: root, extra: [Self.addNotes])
        try await firstRelease.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        try await firstRelease.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        #expect(FileManager.default.fileExists(atPath: paths(root).backup.path), "Clean opens never delete it")

        try await service(root: root, extra: [Self.addNotes, Self.addMore]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(try SQL.tables(paths(root).backup).contains("release_notes"), "The new backup is the database the finished migration produced")
        #expect(try !SQL.tables(paths(root).backup).contains("more_notes"))
    }

    /// Found in the second ISA-21 data-safety review: a migration whose result failed its check used to lose its backup on the next launch.
    @Test func aMigrationThatFailedItsCheckKeepsItsBackupAndIsCheckedAgainOnTheNextOpen() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        await #expect(throws: LocalSetupError.shellMigrationFailed) {
            try await service(root: root, extra: [Self.addNotes]) { $0.checkIntegrity = { _ in false } }
                .openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }

        await #expect(throws: LocalSetupError.shellMigrationFailed) {
            try await service(root: root, extra: [Self.addNotes]) { $0.checkIntegrity = { _ in false } }
                .openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }
        #expect(try !SQL.tables(paths(root).backup).contains("release_notes"), "Still the copy from before the release")

        try await service(root: root, extra: [Self.addNotes]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        #expect(try !SQL.tables(paths(root).backup).contains("release_notes"), "A passing recheck confirms the migration but keeps the backup")

        // Confirmed, so the next release may replace the backup with a copy of this database.
        try await service(root: root, extra: [Self.addNotes, Self.addMore]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        #expect(try SQL.tables(paths(root).backup).contains("release_notes"))
    }

    @Test func anUnreadableMarkerWithNothingPendingIsRecheckedThenConfirmed() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        try await service(root: root, extra: [Self.addNotes]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        let marker = paths(root).database.deletingLastPathComponent().appendingPathComponent("shell.migration.json")
        try Data("{ truncated".utf8).write(to: marker)

        await #expect(throws: LocalSetupError.shellMigrationFailed) {
            try await service(root: root, extra: [Self.addNotes]) { $0.checkIntegrity = { _ in false } }
                .openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }
        try await service(root: root, extra: [Self.addNotes]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        try await service(root: root, extra: [Self.addNotes, Self.addMore]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        #expect(try SQL.tables(paths(root).backup).contains("release_notes"), "Confirmed after the passing recheck, so the next release replaced it")
    }

    @Test func aBackupWithNoMarkerIsKeptRatherThanReplaced() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        let release = service(root: root, extra: [Self.addNotes, Self.failing])
        await #expect(throws: LocalSetupError.shellMigrationFailed) { try await release.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID) }
        try FileManager.default.removeItem(at: paths(root).database.deletingLastPathComponent().appendingPathComponent("shell.migration.json"))

        await #expect(throws: LocalSetupError.shellMigrationFailed) { try await release.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID) }

        #expect(try !SQL.tables(paths(root).backup).contains("release_notes"), "Without a marker, an existing backup may be the only good copy")
    }

    /// Found in the second ISA-21 data-safety review: an unreadable marker used to read as "no marker", letting a new backup replace the good one.
    @Test func anUnreadableMarkerKeepsTheExistingBackup() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        let release = service(root: root, extra: [Self.addNotes, Self.failing])
        await #expect(throws: LocalSetupError.shellMigrationFailed) { try await release.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID) }
        let marker = paths(root).database.deletingLastPathComponent().appendingPathComponent("shell.migration.json")
        try Data("{ truncated".utf8).write(to: marker)

        await #expect(throws: LocalSetupError.shellMigrationFailed) { try await release.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID) }

        #expect(try !SQL.tables(paths(root).backup).contains("release_notes"))
    }

    /// Found in the ISA-21 data-safety review: GRDB rolls back only the failing step, so the reopen after a partial
    /// migration used to replace the good backup with the half-migrated database.
    @Test func aReopenAfterAPartlyAppliedMigrationKeepsTheOriginalBackup() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        let release = service(root: root, extra: [Self.addNotes, Self.failing])
        await #expect(throws: LocalSetupError.shellMigrationFailed) { try await release.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID) }
        #expect(try SQL.tables(paths(root).database).contains("release_notes"), "The first step stayed applied")

        await #expect(throws: LocalSetupError.shellMigrationFailed) {
            try await service(root: root, extra: [Self.addNotes, Self.failing]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }

        #expect(try !SQL.tables(paths(root).backup).contains("release_notes"), "The backup is still the database from before the release")
    }

    /// Found in the ISA-21 data-safety review: an older build ignores migrations it doesn't know and used to discard the backup.
    @Test func aDatabaseMigratedByANewerBuildIsRefusedAndTheBackupKept() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        try await service(root: root, extra: [Self.addNotes]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        await #expect(throws: LocalSetupError.shellNewerThanApp) {
            try await service(root: root).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }

        #expect(FileManager.default.fileExists(atPath: paths(root).backup.path))
        #expect(try SQL.tables(paths(root).database).contains("release_notes"), "The newer build's database is left as it was")
    }

    @Test func aMigrationThatLeavesTheDatabaseFailingItsIntegrityCheckIsReported() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)

        await #expect(throws: LocalSetupError.shellMigrationFailed) {
            try await service(root: root, extra: [Self.addNotes]) { $0.checkIntegrity = { _ in false } }
                .openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }
        #expect(FileManager.default.fileExists(atPath: paths(root).backup.path))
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
