import Foundation
import GRDB
import ModuleKit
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

    /// From the ISA-29 data-safety review: after a restore, the same broken migration runs again on the next unlock. It
    /// must fail again without replacing the good backup with the broken database.
    @Test func aRestoreThenTheSameFailingMigrationKeepsTheGoodBackup() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        await #expect(throws: LocalSetupError.shellMigrationFailed) {
            try await service(root: root, extra: [Self.failing]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }
        let goodBackup = try Data(contentsOf: paths(root).backup)

        try await service(root: root).restoreShellBackup(accountID: "user_server", workspaceID: Self.workspaceID)
        await #expect(throws: LocalSetupError.shellMigrationFailed) {
            try await service(root: root, extra: [Self.failing]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }

        #expect(try Data(contentsOf: paths(root).backup) == goodBackup)
        #expect(ShellDatabaseBackup(databaseURL: paths(root).database).readMarker() == .unresolved)
    }

    /// A restore killed after its marker leaves no live database; reaching the PIN gate finishes it instead of calling
    /// the workspace damaged.
    @Test func anInterruptedRestoreIsFinishedBeforeTheAccountIsChecked() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // One PIN store across launches, as the Keychain is, so the remembered-account check reaches the workspace file.
        let credentials = MemoryPINCredentials()
        let first = LocalAccountSetupService(rootURL: root, credentialStore: credentials, makeWorkspaceID: { Self.workspaceID }, nowMilliseconds: { 1_800_000_000_000 })
        _ = try await first.prepare(accountID: "user_server")
        try await first.createPIN(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
        let relaunched = LocalAccountSetupService(rootURL: root, credentialStore: credentials, extraWorkspaceMigrations: [Self.addNotes])
        try await relaunched.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        struct Killed: Error {}
        var dying = ShellDatabaseBackup(databaseURL: paths(root).database)
        dying.afterRestoreMarker = { throw Killed() }
        #expect(throws: Killed.self) { try dying.restore(stamp: "5") }
        // As if the kill came after the live database moved aside but before the copy was renamed in.
        let aside = paths(root).database.deletingLastPathComponent().appendingPathComponent("shell.broken-5", isDirectory: true)
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: paths(root).database, to: aside.appendingPathComponent("shell.sqlite"))

        let afterKill = LocalAccountSetupService(rootURL: root, credentialStore: credentials)
        let remembered = try await afterKill.rememberedAccount(accountID: "user_server")

        #expect(remembered?.workspaceID == Self.workspaceID)
        #expect(!FileManager.default.fileExists(atPath: ShellDatabaseBackup(databaseURL: paths(root).database).restoreMarkerURL.path))
        #expect(try !SQL.tables(paths(root).database).contains("release_notes"), "The backup from before the release is in place")
        try await afterKill.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
    }

    /// From the ISA-29 delta review: a corrupt file on a normal launch came out as a raw SQLite error, so no restore was offered.
    @Test func aShellDatabaseThatIsNotADatabaseIsReportedCorrupt() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        try Data(repeating: 0x42, count: 8_192).write(to: paths(root).database)

        await #expect(throws: LocalSetupError.shellDatabaseCorrupt) {
            try await service(root: root).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }
    }

    @Test func aStrayFileUnderAMovedAsideNameNeverBlocksFinishingARestore() throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("w", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = folder.appendingPathComponent("shell.sqlite")
        try SQL.exec(database, "CREATE TABLE t (x INTEGER)")
        try ShellDatabaseBackup(databaseURL: database).take(from: DatabaseQueue(path: database.path))
        struct Killed: Error {}
        var dying = ShellDatabaseBackup(databaseURL: database)
        dying.afterRestoreMarker = { throw Killed() }
        #expect(throws: Killed.self) { try dying.restore(stamp: "3") }
        let aside = folder.appendingPathComponent("shell.broken-3", isDirectory: true)
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
        try Data("earlier".utf8).write(to: aside.appendingPathComponent("shell.sqlite"))

        try ShellDatabaseBackup(databaseURL: database).finishInterruptedRestore()

        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: aside.path)) == ["shell.sqlite", "shell.sqlite.1"], "Nothing overwritten")
        #expect(try SQL.tables(database).contains("t"))
    }

    /// ISA-36 fault table, row B2 (second half). A kill before the backup's rename leaves `shell.backup.sqlite.tmp`, here a
    /// full, good copy. It never counts as a backup: none is offered, a restore refuses, and nothing live changes. Nothing
    /// sweeps it at launch either; only the next `take` replaces it (accidental difference 3 in the ISA-36 design note).
    @Test(.timeLimit(.minutes(1))) func aLeftoverTemporaryBackupNeverCountsAsABackup() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try await readyWorkspace(root: root)
        let database = paths(root).database
        let temporary = ShellDatabaseBackup(databaseURL: database).temporaryURL
        try ShellDatabaseBackup(databaseURL: database).take(from: DatabaseQueue(path: database.path))
        try FileManager.default.moveItem(at: paths(root).backup, to: temporary)
        let live = try Data(contentsOf: database)

        let relaunched = service(root: root)

        #expect(await relaunched.hasShellBackup(accountID: "user_server", workspaceID: Self.workspaceID) == false)
        await #expect(throws: LocalSetupError.noShellBackup) {
            try await relaunched.restoreShellBackup(accountID: "user_server", workspaceID: Self.workspaceID)
        }
        try await relaunched.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        #expect(try Data(contentsOf: database) == live)
        #expect(FileManager.default.fileExists(atPath: temporary.path), "Nothing sweeps it at launch")
        #expect(!FileManager.default.fileExists(atPath: paths(root).backup.path))
    }

    /// ISA-36 fault table, row R9. What a restore moved aside is never deleted by any launch path: account checks, setup,
    /// opening the workspace, and module storage all leave `shell.broken-<stamp>/` as it is. Only erasing the account removes it.
    @Test(.timeLimit(.minutes(1))) func aMovedAsideDatabaseSurvivesEveryLaunchPathUntilTheAccountIsErased() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // One PIN store across launches, as the Keychain is, so the account checks reach the workspace.
        let credentials = MemoryPINCredentials()
        let first = LocalAccountSetupService(rootURL: root, credentialStore: credentials, makeWorkspaceID: { Self.workspaceID }, nowMilliseconds: { 1_800_000_000_000 })
        _ = try await first.prepare(accountID: "user_server")
        try await first.createPIN(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
        try await LocalAccountSetupService(rootURL: root, credentialStore: credentials, extraWorkspaceMigrations: [Self.addNotes]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        try await LocalAccountSetupService(rootURL: root, credentialStore: credentials, nowMilliseconds: { 1_900_000_000_000 }).restoreShellBackup(accountID: "user_server", workspaceID: Self.workspaceID)
        let aside = paths(root).database.deletingLastPathComponent().appendingPathComponent("shell.broken-1900000000000", isDirectory: true)
        let movedAside = Set(try FileManager.default.contentsOfDirectory(atPath: aside.path))
        #expect(movedAside.contains("shell.sqlite"))

        for _ in 1...2 {
            let relaunched = LocalAccountSetupService(rootURL: root, credentialStore: credentials)
            #expect(try await relaunched.rememberedAccount(accountID: "user_server")?.workspaceID == Self.workspaceID)
            #expect(try await relaunched.rememberedAccounts().map(\.workspaceID) == [Self.workspaceID])
            #expect(try await relaunched.prepare(accountID: "user_server") == .existingPINRequired(workspaceID: Self.workspaceID))
            try await relaunched.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
            let modules = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID)
            let fixture = ModuleDescriptor(id: ModuleID("dev.fixture"), displayName: "Fixture", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
            _ = try await modules.storageRoot(for: fixture)
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: aside.path)) == movedAside)
        }

        try await LocalAccountSetupService(rootURL: root, credentialStore: credentials).eraseAccount(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(!FileManager.default.fileExists(atPath: aside.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Accounts").path).isEmpty)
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
