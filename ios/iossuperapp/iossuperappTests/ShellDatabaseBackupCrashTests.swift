import Foundation
import GRDB
import Testing
@testable import iossuperapp

/// Shell database restore and backup stopped at every step their existing seams reach, then relaunched (ISA-36 fault
/// table, restore and backup rows, and the per-convention invariant tests).
///
/// No production code changed for these tests (ISA-36 design note, sections 7 and 8): `copyBackup` and `moveFile` are stored
/// closures whose defaults can't use an injected `FileOps`, so routing them through it wouldn't be a pure substitution.
/// Instead the existing seams are wired to one `CrashingFileOps` counter:
/// - Restore: `copyBackup` (a copy step), `afterRestoreMarker` (a checkpoint), and `moveFile` (a move step, then a
///   checkpoint right after it, so a kill can also land after the last move and before the copy is renamed in).
/// - Backup: `availableCapacity`, `checkCopy`, `afterCopy`, and `checkIntegrity`, each a checkpoint before the real work.
///
/// `LocalAccountSetupService.restoreShellBackup` builds its `ShellDatabaseBackup` without `configureBackup`, and so do the
/// two `finishInterruptedRestore` calls on the launch path. So the restore itself, and a recovery killed partway, drive
/// `ShellDatabaseBackup` directly; after its account check, that is all `restoreShellBackup` runs. Every relaunch that
/// decides the outcome is the real service with its real defaults, running what `RootCoordinator.restore()` runs on a cold
/// launch: `rememberedAccount` (which finishes an interrupted restore), then the PIN gate's `unlock`, then `openWorkspace`.
///
/// Limits, on top of those `CrashingFileOps` names:
/// - Only the seamed steps can be killed. The restore marker's write, the `.restoring` file protection and fsync, the
///   creation of `shell.broken-<stamp>/`, the rename of `.restoring` into place, and the marker's removal are direct
///   `FileManager` calls. Each one sits right before or after a seamed step, so the states between them are reached by a
///   kill at the neighboring seam, except two, which stay hand-built in `ShellDatabaseBackupTests`: a kill after the copy,
///   before the marker (R2; here the copy's catch block would remove `.restoring`, which a real kill never runs), and a kill
///   after the rename in, before the marker is removed (R6).
/// - Partial file writes aren't modeled: a step is all or nothing, so a half-written `.restoring` copy is hand-built (R2).
/// - SQLite writes `shell.backup.sqlite.tmp` itself during `take`, outside every seam, and `take`'s catch block removes it
///   even after a simulated kill. So a stale `.tmp` (B2) stays hand-built too, and this sweep only shows that no step
///   before the rename touches the earlier backup.
struct ShellDatabaseBackupCrashTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let pin = "004286"
    /// The stamp of the restore under test.
    static let stamp = "1900000000000"
    /// A folder an earlier restore moved aside, which nothing may ever delete.
    static let earlierQuarantine = "shell.broken-1800000000001"
    /// The row only the pre-restore database has, and only in its WAL.
    static let walOnlyRow = "dev.after"

    enum Outcome: String { case preRestore, restored }

    /// A root folder, the PIN store that goes with it (the Keychain outlives the process), and the exact bytes the
    /// assertions compare against.
    struct Device {
        let root: URL
        let credentials: MemoryPINCredentials
        var preRestoreMain = Data()
        var preRestoreWAL = Data()
        var backup = Data()
        var quarantine: [String: Data] = [:]
    }

    private static func newRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa36-restore-\(UUID().uuidString)", isDirectory: true) }

    private static func folder(_ root: URL) -> URL { WorkspaceLayout.directory(root: root, workspaceID: workspaceID) }

    private static func database(_ root: URL) -> URL { folder(root).appendingPathComponent(WorkspaceLayout.shellDatabaseName) }

    private static func wal(_ root: URL) -> URL { URL(fileURLWithPath: database(root).path + "-wal") }

    private static func aside(_ root: URL) -> URL { folder(root).appendingPathComponent("shell.broken-\(stamp)", isDirectory: true) }

    private static func service(_ root: URL, credentials: MemoryPINCredentials, extra: [(identifier: String, migrate: @Sendable (Database) throws -> Void)] = [], configureBackup: @escaping @Sendable (inout ShellDatabaseBackup) -> Void = { _ in }) -> LocalAccountSetupService {
        LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { workspaceID }, extraWorkspaceMigrations: extra, configureBackup: configureBackup)
    }

    /// Every file in a folder and its bytes (subfolders are left out); empty when the folder isn't there.
    private static func snapshot(_ folder: URL) -> [String: Data] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var files: [String: Data] = [:]
        for name in names { files[name] = try? Data(contentsOf: folder.appendingPathComponent(name)) }
        return files
    }

    private static func walOnlyRows(_ database: URL) throws -> [String] {
        try SQL.strings(database, "SELECT module_id FROM module_state WHERE module_id = '\(walOnlyRow)'")
    }

    /// Commits a row that lives only in the WAL, as an app killed before SQLite checkpointed leaves it: the main file and
    /// its `-wal` are copied while the connection is still open, and put back once it has closed (closing checkpoints and
    /// deletes the WAL). Without its WAL the main file lacks the row, so a restore that parted the two would lose it, and
    /// the byte and row checks below would see that.
    private static func leaveARowOnlyInTheWAL(_ database: URL) throws {
        let staging = newRoot()
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            var configuration = Configuration()
            configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA wal_autocheckpoint = 0") }
            let pool = try DatabasePool(path: database.path, configuration: configuration)
            try pool.write { try $0.execute(sql: "INSERT INTO module_state (module_id, enabled, updated_at_ms) VALUES ('\(walOnlyRow)', 0, 1)") }
            for suffix in ["", "-wal"] {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: database.path + suffix), to: staging.appendingPathComponent("shell.sqlite" + suffix))
            }
            try pool.close()
        }
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(fileURLWithPath: database.path + suffix)) }
        for suffix in ["", "-wal"] {
            try FileManager.default.moveItem(at: staging.appendingPathComponent("shell.sqlite" + suffix), to: URL(fileURLWithPath: database.path + suffix))
        }
    }

    /// A ready account with a backup of its workspace, then a newer state in WAL mode with a row only in its WAL, and a
    /// folder from an earlier restore. Built once per test and copied for each run; no connection is open by then.
    private static func template() async throws -> Device {
        var device = Device(root: newRoot(), credentials: MemoryPINCredentials())
        let setUp = service(device.root, credentials: device.credentials)
        _ = try await setUp.prepare(accountID: "user_server")
        try await setUp.createPIN(accountID: "user_server", workspaceID: workspaceID, pin: pin)
        let database = database(device.root)
        do { try ShellDatabaseBackup(databaseURL: database).take(from: DatabaseQueue(path: database.path)) }
        try leaveARowOnlyInTheWAL(database)
        let earlier = folder(device.root).appendingPathComponent(earlierQuarantine, isDirectory: true)
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        try Data("an earlier restore's database".utf8).write(to: earlier.appendingPathComponent("shell.sqlite"))
        try Data("an earlier restore's WAL".utf8).write(to: earlier.appendingPathComponent("shell.sqlite-wal"))

        device.preRestoreMain = try Data(contentsOf: database)
        device.preRestoreWAL = try Data(contentsOf: wal(device.root))
        device.backup = try Data(contentsOf: ShellDatabaseBackup(databaseURL: database).backupURL)
        device.quarantine = snapshot(earlier)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder(device.root).path)) == ["shell.sqlite", "shell.sqlite-wal", "shell.backup.sqlite", earlierQuarantine])

        // The row really lives only in the WAL: the main file alone lacks it, the pair has it.
        let probe = newRoot()
        try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: probe) }
        try device.preRestoreMain.write(to: probe.appendingPathComponent("alone.sqlite"))
        #expect(try walOnlyRows(probe.appendingPathComponent("alone.sqlite")).isEmpty)
        try device.preRestoreMain.write(to: probe.appendingPathComponent("pair.sqlite"))
        try device.preRestoreWAL.write(to: probe.appendingPathComponent("pair.sqlite-wal"))
        #expect(try walOnlyRows(probe.appendingPathComponent("pair.sqlite")) == [walOnlyRow])
        return device
    }

    /// A copy of the root; the PIN store is shared, since nothing these tests run writes to it.
    private static func copy(_ template: Device) throws -> Device {
        let device = Device(root: newRoot(), credentials: template.credentials, preRestoreMain: template.preRestoreMain, preRestoreWAL: template.preRestoreWAL, backup: template.backup, quarantine: template.quarantine)
        try FileManager.default.copyItem(at: template.root, to: device.root)
        return device
    }

    /// The restore's seams, on `crash`'s counter.
    private static func wired(_ root: URL, _ crash: CrashingFileOps) -> ShellDatabaseBackup {
        var backup = ShellDatabaseBackup(databaseURL: database(root))
        let files = crash.files
        backup.copyBackup = { try files.copyItem(at: $0, to: $1) }
        backup.afterRestoreMarker = { try crash.checkpoint("restore.afterRestoreMarker") }
        backup.moveFile = { from, to in
            try files.moveItem(at: from, to: to)
            try crash.checkpoint("restore.moved \(from.lastPathComponent)")
        }
        return backup
    }

    /// The user's restore, as `restoreShellBackup` runs it after its account check. What it returns or throws is ignored:
    /// after a kill only the disk counts.
    private static func restore(_ device: Device, _ crash: CrashingFileOps) {
        _ = try? wired(device.root, crash).restore(stamp: stamp)
    }

    /// The order of a clean restore, pinned: a reorder of the seamed steps must fail here first. `-shm` and `-journal`
    /// aren't there to move.
    static let cleanOrder = [
        "copyItem shell.backup.sqlite -> shell.sqlite.restoring",
        "checkpoint restore.afterRestoreMarker",
        "moveItem shell.sqlite-wal -> shell.sqlite-wal",
        "checkpoint restore.moved shell.sqlite-wal",
        "moveItem shell.sqlite -> shell.sqlite",
        "checkpoint restore.moved shell.sqlite",
    ]

    /// The launch after the kill, with fresh objects and the real defaults, and the invariant:
    /// - The live database is exactly the pre-restore one (main file and WAL, byte for byte) or exactly the backup, never a
    ///   mix and never missing. Which one depends only on whether the restore marker was written: it is the commit point.
    /// - After a restore, `shell.broken-<stamp>/` holds exactly the pre-restore main file and its WAL, byte for byte: the
    ///   database never parted from its WAL. Before the commit point, no such folder exists.
    /// - The restore marker is resolved and no `.restoring` is left.
    /// - The backup is still there, unchanged, for another try.
    /// - The earlier restore's `shell.broken-` folder is untouched.
    /// - The account is remembered, unlocks, and its workspace opens, with the data of the database that won.
    private static func expectOutcome(_ device: Device, _ outcome: Outcome, _ run: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let comment = Comment(rawValue: "\(run): expected \(outcome)")
        let root = device.root
        let relaunched = service(root, credentials: device.credentials)
        let backup = ShellDatabaseBackup(databaseURL: database(root))

        #expect(try await relaunched.rememberedAccount(accountID: "user_server")?.workspaceID == workspaceID, comment, sourceLocation: sourceLocation)

        // Right after the interrupted restore is resolved, before anything opens the database.
        #expect(!FileManager.default.fileExists(atPath: backup.restoreMarkerURL.path), comment, sourceLocation: sourceLocation)
        #expect(!FileManager.default.fileExists(atPath: backup.restoringURL.path), comment, sourceLocation: sourceLocation)
        let live = try? Data(contentsOf: database(root))
        let liveWAL = try? Data(contentsOf: wal(root))
        switch outcome {
        case .preRestore:
            #expect(live == device.preRestoreMain, comment, sourceLocation: sourceLocation)
            #expect(liveWAL == device.preRestoreWAL, comment, sourceLocation: sourceLocation)
            #expect(!FileManager.default.fileExists(atPath: aside(root).path), comment, sourceLocation: sourceLocation)
        case .restored:
            #expect(live == device.backup, comment, sourceLocation: sourceLocation)
            #expect(liveWAL == nil, comment, sourceLocation: sourceLocation)
            #expect(snapshot(aside(root)) == ["shell.sqlite": device.preRestoreMain, "shell.sqlite-wal": device.preRestoreWAL], comment, sourceLocation: sourceLocation)
        }
        #expect(snapshot(folder(root).appendingPathComponent(earlierQuarantine)) == device.quarantine, comment, sourceLocation: sourceLocation)
        #expect(try Data(contentsOf: backup.backupURL) == device.backup, comment, sourceLocation: sourceLocation)

        #expect(try await relaunched.unlock(accountID: "user_server", workspaceID: workspaceID, pin: pin) == .unlocked, comment, sourceLocation: sourceLocation)
        try await relaunched.openWorkspace(accountID: "user_server", workspaceID: workspaceID)

        #expect(try walOnlyRows(database(root)) == (outcome == .preRestore ? [walOnlyRow] : []), comment, sourceLocation: sourceLocation)
        #expect(snapshot(folder(root).appendingPathComponent(earlierQuarantine)) == device.quarantine, comment, sourceLocation: sourceLocation)
        if outcome == .restored {
            #expect(snapshot(aside(root)) == ["shell.sqlite": device.preRestoreMain, "shell.sqlite-wal": device.preRestoreWAL], "Opening never touches what was moved aside", sourceLocation: sourceLocation)
        }
        #expect(await relaunched.hasShellBackup(accountID: "user_server", workspaceID: workspaceID), comment, sourceLocation: sourceLocation)
    }

    /// The exhaustive restore sweep (fault table rows R1 as a kill, R3 and R4 from the real production order, and a kill
    /// after the last move with no live database at all). Right after each kill it also checks the crash state: the live
    /// database is the pre-restore one, the backup, or missing, and missing only while the marker says the next launch
    /// finishes the restore.
    @Test(.timeLimit(.minutes(1)))
    func aRestoreKilledAtAnySeamEndsAsTheOldOrTheRestoredDatabaseAfterTheNextLaunch() async throws {
        let template = try await Self.template()
        defer { try? FileManager.default.removeItem(at: template.root) }

        // A clean run numbers the steps and pins their order.
        let cleanRun = try Self.copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRun.root) }
        let clean = CrashingFileOps()
        Self.restore(cleanRun, clean)
        #expect(clean.steps.map(\.description) == Self.cleanOrder)
        let copied = try #require(clean.steps.firstIndex { if case .copyItem = $0 { return true } else { return false } })

        for n in 0...clean.steps.count {
            let device = try Self.copy(template)
            defer { try? FileManager.default.removeItem(at: device.root) }
            let crash = CrashingFileOps(killBefore: n)
            Self.restore(device, crash)
            let run = "restore killed before step \(n) (\(crash.blocked.first?.description ?? "none"))"
            #expect(crash.tripped == (n < clean.steps.count), Comment(rawValue: run))

            // The crash state. The marker (written right after the copy) is the commit point; it stays until the restore is done.
            let backup = ShellDatabaseBackup(databaseURL: Self.database(device.root))
            let committed = n > copied && n < clean.steps.count
            #expect(FileManager.default.fileExists(atPath: backup.restoreMarkerURL.path) == committed, Comment(rawValue: run))
            #expect(FileManager.default.fileExists(atPath: backup.restoringURL.path) == committed, Comment(rawValue: run))
            let live = try? Data(contentsOf: Self.database(device.root))
            if let live {
                #expect(live == device.preRestoreMain || live == device.backup, Comment(rawValue: run))
            } else {
                #expect(committed, "\(run): the live database is missing only while the marker promises to finish")
            }
            #expect(Self.snapshot(Self.folder(device.root).appendingPathComponent(Self.earlierQuarantine)) == device.quarantine, Comment(rawValue: run))

            try await Self.expectOutcome(device, n > copied ? .restored : .preRestore, run)
        }
    }

    /// The recovery launch can die too, at any move it makes when it finishes the restore (and after the last one, before
    /// the rename in). The launch after that still ends with the restored database and one folder holding the old database
    /// and its WAL.
    @Test(.timeLimit(.minutes(1)))
    func aRecoveryLaunchKilledAtAnySeamStillEndsRestored() async throws {
        let template = try await Self.template()
        defer { try? FileManager.default.removeItem(at: template.root) }
        let cleanRun = try Self.copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRun.root) }
        let clean = CrashingFileOps()
        Self.restore(cleanRun, clean)
        #expect(clean.steps.map(\.description) == Self.cleanOrder)
        let copied = try #require(clean.steps.firstIndex { if case .copyItem = $0 { return true } else { return false } })

        // Only a kill after the marker (written right after the copy) and before the end leaves a restore to finish.
        for killedAt in (copied + 1)..<clean.steps.count {
            // A clean recovery from this crash state numbers its steps: the moves not yet made, each with its checkpoint.
            let probeDevice = try Self.copy(template)
            defer { try? FileManager.default.removeItem(at: probeDevice.root) }
            Self.restore(probeDevice, CrashingFileOps(killBefore: killedAt))
            let probe = CrashingFileOps()
            try Self.wired(probeDevice.root, probe).finishInterruptedRestore()
            let resumeAt = max(2, killedAt + killedAt % 2)
            #expect(probe.steps.map(\.description) == Array(Self.cleanOrder[resumeAt...]), "killed before step \(killedAt)")

            for m in 0...probe.steps.count {
                let device = try Self.copy(template)
                defer { try? FileManager.default.removeItem(at: device.root) }
                Self.restore(device, CrashingFileOps(killBefore: killedAt))
                let crash = CrashingFileOps(killBefore: m)
                // `finishInterruptedRestore` is the first thing the launch's `rememberedAccount` changes anything with.
                try? Self.wired(device.root, crash).finishInterruptedRestore()

                let run = "restore killed before step \(killedAt), recovery killed before step \(m) (\(crash.blocked.first?.description ?? "none"))"
                try await Self.expectOutcome(device, .restored, run)
            }
        }
    }

    /// The backup a release migration takes, stopped at each of its seams, then relaunched with the same release
    /// (`configureBackup`'s seams). The invariant (design note, "Backup"): `shell.backup.sqlite` is always either the
    /// earlier backup, byte for byte, or a checked copy of the database just before this release, never the migrated one;
    /// and after the next launch the migration is done and confirmed, with that copy as the backup.
    @Test(.timeLimit(.minutes(1)))
    func aBackupKilledAtAnySeamKeepsTheEarlierBackupOrACheckedCopyAndTheNextLaunchFinishes() async throws {
        let addNotes: (identifier: String, migrate: @Sendable (Database) throws -> Void) = ("test-v99-notes", { try $0.execute(sql: "CREATE TABLE release_notes (text TEXT)") })
        let addMore: (identifier: String, migrate: @Sendable (Database) throws -> Void) = ("test-v100-more", { try $0.execute(sql: "CREATE TABLE more_notes (text TEXT)") })

        // An account that went through one release: its backup is from before that release, and that migration is confirmed.
        let templateRoot = Self.newRoot()
        defer { try? FileManager.default.removeItem(at: templateRoot) }
        let credentials = MemoryPINCredentials()
        let setUp = Self.service(templateRoot, credentials: credentials)
        _ = try await setUp.prepare(accountID: "user_server")
        try await setUp.createPIN(accountID: "user_server", workspaceID: Self.workspaceID, pin: Self.pin)
        try await Self.service(templateRoot, credentials: credentials, extra: [addNotes]).openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        let probe = ShellDatabaseBackup(databaseURL: Self.database(templateRoot))
        let earlierBackup = try Data(contentsOf: probe.backupURL)
        #expect(try !SQL.tables(probe.backupURL).contains("release_notes"))
        #expect(probe.readMarker() == .finished)

        /// The next release's open, with the backup's seams on `crash`'s counter.
        func nextRelease(_ root: URL, _ crash: CrashingFileOps) async {
            let release = Self.service(root, credentials: credentials, extra: [addNotes, addMore]) { backup in
                let capacity = backup.availableCapacity
                backup.availableCapacity = { url in try crash.checkpoint("backup.availableCapacity"); return try capacity(url) }
                let checkCopy = backup.checkCopy
                backup.checkCopy = { copy in try crash.checkpoint("backup.checkCopy"); return try checkCopy(copy) }
                backup.afterCopy = { try crash.checkpoint("backup.afterCopy") }
                let checkIntegrity = backup.checkIntegrity
                backup.checkIntegrity = { database in try crash.checkpoint("backup.checkIntegrity"); return try checkIntegrity(database) }
            }
            try? await release.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }

        let cleanRoot = Self.newRoot()
        defer { try? FileManager.default.removeItem(at: cleanRoot) }
        try FileManager.default.copyItem(at: templateRoot, to: cleanRoot)
        let clean = CrashingFileOps()
        await nextRelease(cleanRoot, clean)
        #expect(clean.steps.map(\.description) == ["checkpoint backup.availableCapacity", "checkpoint backup.checkCopy", "checkpoint backup.afterCopy", "checkpoint backup.checkIntegrity"])
        // The rename into `shell.backup.sqlite` comes right after `afterCopy`.
        let renamedAfter = try #require(clean.steps.firstIndex(of: .checkpoint("backup.afterCopy")))

        for n in 0...clean.steps.count {
            let root = Self.newRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.copyItem(at: templateRoot, to: root)
            let crash = CrashingFileOps(killBefore: n)
            await nextRelease(root, crash)
            let comment = Comment(rawValue: "backup killed before step \(n) (\(crash.blocked.first?.description ?? "none"))")
            let backup = ShellDatabaseBackup(databaseURL: Self.database(root))

            // The crash state: the earlier backup until the rename, then a copy of the database before this release.
            if n <= renamedAfter {
                #expect(try Data(contentsOf: backup.backupURL) == earlierBackup, comment)
                #expect(backup.readMarker() == .finished, comment)
                #expect(try !SQL.tables(Self.database(root)).contains("more_notes"), "Nothing migrated without a new backup")
            } else {
                #expect(try SQL.tables(backup.backupURL).contains("release_notes"), comment)
                #expect(try !SQL.tables(backup.backupURL).contains("more_notes"), comment)
                #expect(backup.readMarker() == (n < clean.steps.count ? .unresolved : .finished), comment)
            }
            #expect(!FileManager.default.fileExists(atPath: backup.temporaryURL.path), comment)

            let relaunched = Self.service(root, credentials: credentials, extra: [addNotes, addMore])
            #expect(try await relaunched.rememberedAccount(accountID: "user_server")?.workspaceID == Self.workspaceID, comment)
            #expect(try await relaunched.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: Self.pin) == .unlocked, comment)
            try await relaunched.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

            #expect(try SQL.tables(Self.database(root)).contains("more_notes"), comment)
            #expect(try SQL.tables(backup.backupURL).contains("release_notes"), comment)
            #expect(try !SQL.tables(backup.backupURL).contains("more_notes"), "The backup is never the migrated database")
            #expect(backup.readMarker() == .finished, comment)
            #expect(!FileManager.default.fileExists(atPath: backup.temporaryURL.path), comment)
        }
    }
}
