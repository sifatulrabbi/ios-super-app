import Foundation
import SQLite3
import Synchronization
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// Another connection holding the database's write lock until released, like a second writer mid-transaction.
private final class WriteLockHolder: @unchecked Sendable {
    private var connection: OpaquePointer?

    init(path: String) throws {
        struct OpenFailed: Error {}
        guard sqlite3_open(path, &connection) == SQLITE_OK, sqlite3_exec(connection, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw OpenFailed() }
    }

    func release() {
        sqlite3_exec(connection, "COMMIT", nil, nil, nil)
        sqlite3_close(connection)
    }
}

/// Clear Data on real files and the real shell database: one module, one account, crash-safe.
struct ShellModuleClearDataTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let otherWorkspaceID = "01BX5ZZKBKACTAV9WEVGEMMVRZ"
    let fixture = ModuleDescriptor(id: ModuleID("dev.fixture"), displayName: "Fixture", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
    let other = ModuleDescriptor(id: ModuleID("dev.other"), displayName: "Other", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)

    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa23-\(UUID().uuidString)", isDirectory: true) }

    private func workspace(_ root: URL, accountID: String = "user_server", workspaceID: String = workspaceID, clock: @escaping @Sendable () -> Int64 = Self.wallClock) async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
        _ = try await service.prepare(accountID: accountID)
        try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID, nowMilliseconds: clock)
    }

    /// The same clock `ShellModuleWorkspace` uses by default.
    static let wallClock: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }

    private struct RowsFailed: Error {}

    private func database(_ root: URL, workspaceID: String = workspaceID) -> URL {
        root.appendingPathComponent("Accounts/\(workspaceID)/shell.sqlite")
    }

    private func modules(_ root: URL, workspaceID: String = workspaceID) -> URL {
        root.appendingPathComponent("Accounts/\(workspaceID)/modules", isDirectory: true)
    }

    /// Gives a module data, a setting, a session, and a migration row, as real use would.
    private func populate(_ workspace: ShellModuleWorkspace, _ descriptor: ModuleDescriptor) async throws {
        let root = try await workspace.storageRoot(for: descriptor)
        try Data("precious".utf8).write(to: root.appendingPathComponent("notes.txt"))
        try await workspace.settingsStorage(for: descriptor).save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":10}"#.utf8)))
        _ = try await workspace.sessions.openOrReuse(for: descriptor.id)
    }

    @Test func removesOnlyThisModulesDataSettingsAndSessions() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await populate(workspace, fixture)
        try await populate(workspace, other)
        try SQL.exec(database(root), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('m1', 'dev.fixture', 1, 2, 'completed', 1)")

        try await workspace.clearData(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path) == ["dev.other"])
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_settings") == ["dev.other"])
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions") == ["dev.other"])
        #expect(try SQL.strings(database(root), "SELECT state || ':' || error_code FROM module_migrations") == ["failed:cleared"], "Even a completed row is closed")
        #expect(try await workspace.settingsStorage(for: fixture).load() == nil)
    }

    @Test func theOtherAccountsSameModuleIsUntouched() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await workspace(root)
        let second = try await workspace(root, accountID: "user_other", workspaceID: Self.otherWorkspaceID)
        try await populate(first, fixture)
        try await populate(second, fixture)

        try await first.clearData(for: fixture)

        #expect(FileManager.default.fileExists(atPath: modules(root, workspaceID: Self.otherWorkspaceID).appendingPathComponent("dev.fixture/data-v1/notes.txt").path))
        #expect(try await second.settingsStorage(for: fixture).load() != nil)
        #expect(try await second.sessions.openSessions().count == 1)
    }

    @Test func aClearedModuleStartsAgainOnAnEmptyFolder() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await populate(workspace, fixture)

        try await workspace.clearData(for: fixture)
        let fresh = try await workspace.storageRoot(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
    }

    /// A crash while removing the files leaves a `.deleted-*` folder; its clear already finished, so any start sweeps it.
    @Test func aFinishedClearsLeftoverFilesAreSweptAndNeverUsed() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let leftover = modules(root).appendingPathComponent(".deleted-01J0000000000000000000000A-dev.fixture/data-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: leftover.appendingPathComponent("notes.txt"))

        let fresh = try await workspace.storageRoot(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path) == ["dev.fixture"])
    }

    /// Found in the ISA-23 data-safety review: a crash right after the rename started the module on empty data with its
    /// old settings and session. The module's next storage preparation now finishes that clear first.
    @Test func aCrashAfterTheRenameIsFinishedBeforeTheModuleStartsAgain() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await populate(workspace, fixture)
        try await populate(workspace, other)
        // What a crash right after the rename leaves, for both modules.
        try FileManager.default.moveItem(at: modules(root).appendingPathComponent("dev.fixture"), to: modules(root).appendingPathComponent(".clearing-01J0000000000000000000000A-dev.fixture"))
        try FileManager.default.moveItem(at: modules(root).appendingPathComponent("dev.other"), to: modules(root).appendingPathComponent(".clearing-01J0000000000000000000000B-dev.other"))

        let fresh = try await workspace.storageRoot(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
        #expect(try await workspace.settingsStorage(for: fixture).load() == nil)
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions") == ["dev.other"])
        #expect(try await workspace.settingsStorage(for: other).load() != nil, "Another module's interrupted clear waits for that module's own start")
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path).sorted() == [".clearing-01J0000000000000000000000B-dev.other", "dev.fixture"])
    }

    /// Found in the ISA-23 data-safety review: a database failure after the rename reported failure but lost the data.
    @Test func aDatabaseFailureAfterTheRenameChangesNothing() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let setUp = try await workspace(root)
        try await populate(setUp, fixture)
        let failing = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, beforeClearingRows: { throw RowsFailed() })

        await #expect(throws: RowsFailed.self) { try await failing.clearData(for: fixture) }

        #expect(FileManager.default.fileExists(atPath: modules(root).appendingPathComponent("dev.fixture/data-v1/notes.txt").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path) == ["dev.fixture"])
        #expect(try await setUp.settingsStorage(for: fixture).load() != nil)
        #expect(try await setUp.sessions.openSessions().count == 1)
    }

    /// Raised in the ISA-23 delta review: with approachable concurrency a nonisolated async method can run on its caller's
    /// actor, and the host calls this from the main actor. The database step may wait 5 s for another writer.
    @MainActor @Test func theClearRunsOffTheMainThreadEvenWhenTheHostCallsFromIt() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await workspace(root)
        let onMain = Mutex<Bool?>(nil)
        let workspace: any ModuleWorkspace = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, beforeClearingRows: {
            onMain.withLock { $0 = Thread.isMainThread }
        })

        try await workspace.clearData(for: fixture)

        #expect(onMain.withLock { $0 } == false)
    }

    @Test func onlyAWellFormedClearingNameNamesAModule() {
        #expect(ShellModuleWorkspace.clearedModule(named: ".clearing-01J0000000000000000000000A-dev.my-module") == "dev.my-module")
        #expect(ShellModuleWorkspace.clearedModule(named: ".clearing-01J0000000000000000000000A-") == nil)
        #expect(ShellModuleWorkspace.clearedModule(named: ".clearing-notaulid-dev.fixture") == nil)
        #expect(ShellModuleWorkspace.clearedModule(named: ".deleted-01J0000000000000000000000A-dev.fixture") == nil)
        #expect(ShellModuleWorkspace.clearedModule(named: "dev.fixture") == nil)
    }

    /// ISA-60: the clear's ULID, which keys its marker, is read only from a well-formed `.clearing-` name.
    @Test func aClearingNameCarriesItsClearsID() {
        #expect(ShellModuleWorkspace.clearID(named: ".clearing-01J0000000000000000000000A-dev.fixture") == "01J0000000000000000000000A")
        #expect(ShellModuleWorkspace.clearID(named: ".clearing-01J0000000000000000000000A-") == nil)
        #expect(ShellModuleWorkspace.clearID(named: ".deleted-01J0000000000000000000000A-dev.fixture") == nil)
        #expect(ShellModuleWorkspace.clearID(named: ".clearing-notaulid-dev.fixture") == nil)
    }

    /// Each shell call opens its own connection; a second writer waits for the first instead of failing with SQLITE_BUSY.
    @Test func aWriteWaitsForAnotherConnectionsWriteInsteadOfFailing() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let blocker = try WriteLockHolder(path: database(root).path)
        let release = Task.detached {
            try await Task.sleep(for: .milliseconds(300))
            blocker.release()
        }

        try await workspace.settingsStorage(for: fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data("{}".utf8)))

        try await release.value
        #expect(try await workspace.settingsStorage(for: fixture).load() != nil)
    }

    // MARK: Crash points of a clear (ISA-36 fault table, rows C4, C6, C8)
    //
    // The steps of `clearData`: (1) rename `modules/<id>` to `.clearing-<ulid>-<id>`, (2) delete the module's shell rows,
    // (3) rename `.clearing-…` to `.deleted-…`, (4) remove `.deleted-…`. Each test builds by hand what a kill or a failure
    // leaves, then "relaunches" with a fresh `ShellModuleWorkspace` on the same root and checks only the disk and the database.

    /// What step (2) does, in one transaction: the rows go and the clear's marker (ISA-60) records it.
    private func deleteRowsAsTheClearDoes(_ root: URL, _ id: String, clear: String) throws {
        try SQL.exec(database(root), """
            BEGIN;
            DELETE FROM module_settings WHERE module_id = '\(id)';
            DELETE FROM module_sessions WHERE module_id = '\(id)';
            UPDATE module_migrations SET state = 'failed', error_code = 'cleared' WHERE module_id = '\(id)';
            INSERT INTO shell_settings (key, value, updated_at_ms) VALUES ('\(ShellModuleWorkspace.clearMarkerPrefix)\(clear)', '\(id)', 1);
            COMMIT;
            """)
    }

    private static let clearingPrefix = ShellModuleWorkspace.clearingPrefix
    private static let deletedPrefix = ShellModuleWorkspace.deletedPrefix

    private func relaunched(_ root: URL, clock: @escaping @Sendable () -> Int64 = Self.wallClock) -> ShellModuleWorkspace {
        ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, nowMilliseconds: clock)
    }

    /// C4. Kill after the rows were deleted, before the `.deleted-` rename: the clear's marker says its rows are gone, so
    /// the module's next start leaves the rows alone, a setting saved after the commit included (ISA-60), and only removes
    /// the folder and the marker.
    @Test(.timeLimit(.minutes(1))) func aKillAfterTheRowsBeforeTheSecondRenameIsFinishedBeforeTheModuleStarts() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await populate(workspace, fixture)
        try await populate(workspace, other)
        try SQL.exec(database(root), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('m1', 'dev.fixture', 1, 2, 'completed', 1)")
        try FileManager.default.moveItem(at: modules(root).appendingPathComponent("dev.fixture"), to: modules(root).appendingPathComponent(".clearing-01J0000000000000000000000A-dev.fixture"))
        try deleteRowsAsTheClearDoes(root, "dev.fixture", clear: "01J0000000000000000000000A")
        let savedAfter = StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":20}"#.utf8))
        try await workspace.settingsStorage(for: fixture).save(savedAfter)

        let fresh = try await relaunched(root).storageRoot(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path).sorted() == ["dev.fixture", "dev.other"])
        #expect(try await relaunched(root).settingsStorage(for: fixture).load() == savedAfter, "A setting saved after the commit survives")
        #expect(try markers(root).isEmpty)
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions") == ["dev.other"])
        #expect(try SQL.strings(database(root), "SELECT state || ':' || error_code FROM module_migrations") == ["failed:cleared"])
        #expect(FileManager.default.fileExists(atPath: modules(root).appendingPathComponent("dev.other/data-v1/notes.txt").path))
    }

    /// C8. Two interrupted clears of one module (say a clear whose move back failed, then a second clear): one start finishes both.
    @Test(.timeLimit(.minutes(1))) func twoInterruptedClearsOfOneModuleAreBothFinishedInOneStart() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await populate(workspace, fixture)
        try FileManager.default.moveItem(at: modules(root).appendingPathComponent("dev.fixture"), to: modules(root).appendingPathComponent(".clearing-01J0000000000000000000000A-dev.fixture"))
        let second = modules(root).appendingPathComponent(".clearing-01J0000000000000000000000B-dev.fixture/data-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data("older".utf8).write(to: second.appendingPathComponent("notes.txt"))

        let fresh = try await relaunched(root).storageRoot(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path) == ["dev.fixture"])
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_settings").isEmpty)
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions").isEmpty)
    }

    /// Makes `.deleted-<suffix>` for the one `.clearing-<suffix>` folder exist and impossible to remove, so the
    /// `.clearing-` to `.deleted-` rename keeps failing (the destination is taken) and the sweep can't clear the way.
    private static func blockTheDeletedRename(in modules: URL) throws -> URL {
        let clearing = try #require(try FileManager.default.contentsOfDirectory(atPath: modules.path).first { $0.hasPrefix(clearingPrefix) })
        let locked = modules.appendingPathComponent(deletedPrefix + clearing.dropFirst(clearingPrefix.count), isDirectory: true).appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("pinned".utf8).write(to: locked.appendingPathComponent("pinned.txt"))
        // Read and search only: nothing inside can be unlinked, so removing the folder fails partway and leaves it.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        return locked
    }

    /// Gives the locked folder back its write permission, so the test's root can be removed.
    private static func unlock(_ blocker: borrowing Mutex<URL?>) {
        if let locked = blocker.withLock({ $0 }) { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
    }

    /// A clear on `clock` whose `.clearing-` to `.deleted-` rename keeps failing until the folder given to `locked` is unlocked.
    private func stuckClear(_ root: URL, clock: @escaping @Sendable () -> Int64, locked: @escaping @Sendable (URL) -> Void) async throws {
        let modulesFolder = modules(root)
        // Runs after step (1), so the `.clearing-` name, with its fresh ULID, is known.
        let clearing = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, nowMilliseconds: clock, beforeClearingRows: {
            locked(try Self.blockTheDeletedRename(in: modulesFolder))
        })
        try await clearing.clearData(for: fixture)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: modulesFolder.path)
        #expect(leftovers.filter { $0.hasPrefix(Self.clearingPrefix) }.count == 1, "The clear reported success but `.clearing-…` stays")
    }

    private func clearingLeftovers(_ root: URL) throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: modules(root).path).filter { $0.hasPrefix(Self.clearingPrefix) }.count
    }

    /// This module's clear markers in `shell_settings`, as the ULIDs they name.
    private func markers(_ root: URL) throws -> [String] {
        try SQL.strings(database(root), "SELECT substr(key, 14) FROM shell_settings WHERE key GLOB 'module_clear.*' ORDER BY key")
    }

    /// C6, fixed by ISA-60 (ISA-36 design note, accidental difference 5). When the `.clearing-` to `.deleted-` rename keeps
    /// failing, `clearData` still reports success and `.clearing-…` stays, so every later start of the module tries to
    /// finish that clear again. It used to delete the settings and sessions saved since the clear each time; now the
    /// clear's marker says its rows are already gone, so only the folder is left to discard. Once the rename works, one
    /// more start removes the folder and its marker.
    @Test(.timeLimit(.minutes(1))) func aStuckClearingFolderNoLongerWipesWhatTheModuleSavesAfterTheClear() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = HandClock(10_000)
        let workspace = try await workspace(root, clock: clock.now)
        try await populate(workspace, fixture)
        let blocker = Mutex<URL?>(nil)
        defer { Self.unlock(blocker) }

        clock.set(20_000)
        try await stuckClear(root, clock: clock.now, locked: { url in blocker.withLock { $0 = url } })
        #expect(try await workspace.settingsStorage(for: fixture).load() == nil)

        // Next launch: the module starts on an empty folder, and the person saves a setting and some data.
        clock.set(30_000)
        let firstStart = try await relaunched(root, clock: clock.now).storageRoot(for: fixture)
        #expect(try FileManager.default.contentsOfDirectory(atPath: firstStart.path).isEmpty)
        try Data("new".utf8).write(to: firstStart.appendingPathComponent("notes.txt"))
        try await relaunched(root, clock: clock.now).settingsStorage(for: fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":20}"#.utf8)))
        _ = try await relaunched(root, clock: clock.now).sessions.openOrReuse(for: fixture.id)

        // The launch after: the stuck `.clearing-…` is finished again, and what was saved since the clear stays.
        clock.set(40_000)
        let secondStart = try await relaunched(root, clock: clock.now).storageRoot(for: fixture)
        #expect(try await relaunched(root).settingsStorage(for: fixture).load()?.payload == Data(#"{"step":20}"#.utf8), "Settings saved after the clear survive")
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions") == ["dev.fixture"], "So does the session")
        #expect(try String(contentsOf: secondStart.appendingPathComponent("notes.txt"), encoding: .utf8) == "new", "Files are not touched")
        #expect(try clearingLeftovers(root) == 1)
        #expect(try markers(root).count == 1)

        // Once the rename can work again, one more start removes the folder for good.
        Self.unlock(blocker)
        clock.set(50_000)
        _ = try await relaunched(root, clock: clock.now).storageRoot(for: fixture)
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path) == ["dev.fixture"])
        #expect(try markers(root).isEmpty)
        #expect(try await relaunched(root).settingsStorage(for: fixture).load()?.payload == Data(#"{"step":20}"#.utf8))
        #expect(try String(contentsOf: firstStart.appendingPathComponent("notes.txt"), encoding: .utf8) == "new")
    }

    /// Copies data-v1 into data-v2 unchanged.
    private static let copyMigration = ModuleStorageMigration(oldestSupportedVersion: 1, migrate: { _, _ in }, validate: { _ in })

    /// ISA-60's proof, with the clock running on and with it set a day back after the clear (rows saved since then look
    /// older than the clear). A stuck clear, then a setting, a session and an update that migrates data-v1 to data-v2,
    /// then three more starts. Before the fix, every start cleared the rows again: the `switched` row became
    /// `failed/cleared`, and the migrator, finding data-v1 beside data-v2 with no row pairing them, refused to start the
    /// module (`storageUnsupported`) until account erase.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aStuckClearingFolderLeavesWhatTheModuleSavesAfterTheClearAlone(clockWentBack: Bool) async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Self.wallClock()
        let clock = HandClock(start)
        try await populate(try await workspace(root, clock: clock.now), fixture)
        let blocker = Mutex<URL?>(nil)
        defer { Self.unlock(blocker) }

        try await stuckClear(root, clock: clock.now, locked: { url in blocker.withLock { $0 = url } })
        #expect(try markers(root).count == 1, "The clear's rows are recorded as gone")

        // Next launch: the module starts on an empty data-v1, and the person saves a setting, a session and a file.
        var time = clockWentBack ? start - 86_400_000 : start + 60_000
        clock.set(time)
        let v1 = try await relaunched(root, clock: clock.now).storageRoot(for: fixture)
        try Data("new".utf8).write(to: v1.appendingPathComponent("notes.txt"))
        try await relaunched(root, clock: clock.now).settingsStorage(for: fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":20}"#.utf8)))
        _ = try await relaunched(root, clock: clock.now).sessions.openOrReuse(for: fixture.id)

        // An update: the module's data moves to data-v2 and the journal row says `switched`.
        time += 1_000
        clock.set(time)
        let fixtureV2 = ModuleDescriptor(id: fixture.id, displayName: "Fixture", systemImage: "square", releaseVersion: "2.0.0", storageSchemaVersion: 2, enabledByDefault: true)
        let migrated = try await relaunched(root, clock: clock.now).prepareStorage(for: fixtureV2, migration: Self.copyMigration)
        #expect(migrated.lastPathComponent == "data-v2")

        // Three more starts, with the `.clearing-` folder still stuck.
        for n in 1...3 {
            time += 1_000
            clock.set(time)
            let again = try await relaunched(root, clock: clock.now).prepareStorage(for: fixtureV2, migration: Self.copyMigration)
            #expect(again.lastPathComponent == "data-v2", "Start \(n): the module starts")
        }

        #expect(try SQL.strings(database(root), "SELECT state || ':' || IFNULL(error_code, '') FROM module_migrations") == ["switched:"], "The migration made after the clear stays `switched`")
        #expect(try await relaunched(root).settingsStorage(for: fixtureV2).load()?.payload == Data(#"{"step":20}"#.utf8))
        #expect(try SQL.strings(database(root), "SELECT module_id || ':' || state FROM module_sessions") == ["dev.fixture:open"])
        #expect(try String(contentsOf: migrated.appendingPathComponent("notes.txt"), encoding: .utf8) == "new")
        #expect(try clearingLeftovers(root) == 1)
        #expect(try markers(root).count == 1)
    }

    /// ISA-60: a clear killed between its rename and its rows' commit leaves no marker, so the next start clears every row
    /// of the module, including rows stamped later than the clear because the clock had been set back before it. (A rule
    /// that went by timestamps would have kept those rows beside the module's empty data.)
    @Test(.timeLimit(.minutes(1))) func aClearKilledBeforeItsRowsClearsThemAllEvenWithTheClockSetBack() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        // The rows are stamped a year ahead of the clear's ULID: the clock was set back between the saves and the clear.
        let ahead = Self.wallClock() + 365 * 86_400_000
        try await populate(try await workspace(root, clock: { ahead }), fixture)
        let crash = CrashingFileOps(killBefore: 1)
        let clearing = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, beforeClearingRows: { try crash.checkpoint("beforeClearingRows") }, files: crash.files)

        _ = try? await clearing.clearData(for: fixture)
        #expect(crash.steps.count == 1 && crash.tripped, "Killed right after the rename")
        #expect(try clearingLeftovers(root) == 1)
        #expect(try markers(root).isEmpty)

        let fresh = try await relaunched(root).storageRoot(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_settings").isEmpty)
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions").isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path) == ["dev.fixture"])
        #expect(try markers(root).isEmpty, "The marker the start recorded went with the folder")
    }

    private struct RenameFailed: Error {}

    /// ISA-60: two leftover clears of one module, one with a marker and one without. The rows are cleared once, for the
    /// unmarked one, which gets its marker in the same transaction; then both folders and markers go.
    @Test(.timeLimit(.minutes(1))) func ofTwoLeftoverClearsTheUnmarkedOneClearsTheRowsOnceAndBothKeepAMarkerUntilDiscarded() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try await populate(try await workspace(root), fixture)
        try FileManager.default.moveItem(at: modules(root).appendingPathComponent("dev.fixture"), to: modules(root).appendingPathComponent(".clearing-01J0000000000000000000000A-dev.fixture"))
        try FileManager.default.createDirectory(at: modules(root).appendingPathComponent(".clearing-01J0000000000000000000000B-dev.fixture/data-v1", isDirectory: true), withIntermediateDirectories: true)
        try SQL.exec(database(root), "INSERT INTO shell_settings (key, value, updated_at_ms) VALUES ('module_clear.01J0000000000000000000000A', 'dev.fixture', 1)")
        // The renames to `.deleted-` fail at first, so what the start recorded can be seen.
        let steps = Mutex<[String]>([])
        let stuck = FileOps(beforeStep: { step in
            steps.withLock { $0.append(step.description) }
            if case let .moveItem(_, to) = step, (to as NSString).lastPathComponent.hasPrefix(ShellModuleWorkspace.deletedPrefix) { throw RenameFailed() }
        })

        _ = try await ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, files: stuck).storageRoot(for: fixture)

        #expect(steps.withLock { $0 }.filter { $0 == "checkpoint finishInterruptedClears.deleteShellRows" }.count == 1, "The rows are cleared once")
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_settings").isEmpty)
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions").isEmpty)
        #expect(try markers(root) == ["01J0000000000000000000000A", "01J0000000000000000000000B"])
        #expect(try clearingLeftovers(root) == 2)

        // A setting saved now is after both clears; once the renames work, the folders and markers go and it stays.
        try await relaunched(root).settingsStorage(for: fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":20}"#.utf8)))
        _ = try await relaunched(root).storageRoot(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path) == ["dev.fixture"])
        #expect(try markers(root).isEmpty)
        #expect(try await relaunched(root).settingsStorage(for: fixture).load()?.payload == Data(#"{"step":20}"#.utf8))
    }

    /// ISA-60: a marker lives only as long as its folder. A finished clear leaves none; one leaked by a kill between the
    /// discard and the marker's removal is swept by the module's next start, and never stands in for a later clear.
    @Test(.timeLimit(.minutes(1))) func aClearsMarkerGoesWithItsFolderAndALeakedOneIsSweptWithoutAffectingALaterClear() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await populate(workspace, fixture)
        let migrationsBefore = try SQL.strings(database(root), "SELECT identifier FROM grdb_migrations ORDER BY rowid")

        try await workspace.clearData(for: fixture)
        #expect(try markers(root).isEmpty, "Gone with the folder")

        // A leaked marker, and another module's, which this module's start leaves alone.
        let leak = "INSERT INTO shell_settings (key, value, updated_at_ms) VALUES ('module_clear.01J0000000000000000000000A', 'dev.fixture', 1)"
        try SQL.exec(database(root), leak)
        try SQL.exec(database(root), "INSERT INTO shell_settings (key, value, updated_at_ms) VALUES ('module_clear.01J0000000000000000000000B', 'dev.other', 1)")
        _ = try await relaunched(root).storageRoot(for: fixture)
        #expect(try markers(root) == ["01J0000000000000000000000B"], "Swept by the next start")

        // Leaked again, then a later clear is killed between its rename and its rows: its rows still all go.
        try SQL.exec(database(root), leak)
        try await populate(workspace, fixture)
        try FileManager.default.moveItem(at: modules(root).appendingPathComponent("dev.fixture"), to: modules(root).appendingPathComponent(".clearing-01J0000000000000000000000C-dev.fixture"))

        let fresh = try await relaunched(root).storageRoot(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_settings").isEmpty)
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions").isEmpty)
        #expect(try markers(root) == ["01J0000000000000000000000B"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path) == ["dev.fixture"])
        // The markers live in an existing table: clearing and recovering add no shell migration, and none is about them.
        let migrationsAfter = try SQL.strings(database(root), "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        #expect(migrationsAfter == migrationsBefore)
        #expect(!migrationsAfter.contains { $0.contains("clear") || $0.contains("marker") })
    }

    /// ISA-60: the marker is written in the clear's one transaction, last, so a failure there rolls the deletes back too
    /// and the folder moves back: nothing is lost and nothing claims the rows are gone.
    @Test(.timeLimit(.minutes(1))) func aClearWhoseTransactionFailsDeletesNothingAndLeavesNoMarker() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await populate(workspace, fixture)
        try SQL.exec(database(root), "CREATE TRIGGER refuse_markers BEFORE INSERT ON shell_settings WHEN NEW.key GLOB 'module_clear.*' BEGIN SELECT RAISE(ABORT, 'refused'); END")

        await #expect(throws: (any Error).self) { try await workspace.clearData(for: fixture) }

        #expect(FileManager.default.fileExists(atPath: modules(root).appendingPathComponent("dev.fixture/data-v1/notes.txt").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path) == ["dev.fixture"])
        #expect(try await workspace.settingsStorage(for: fixture).load() != nil)
        #expect(try await workspace.sessions.openSessions().count == 1)
        #expect(try markers(root).isEmpty)
    }

    /// Found in the ISA-60 review: a start that couldn't list `modules/` took it as empty, so the stuck clear's marker
    /// looked leaked and was swept, and the next start cleared again the rows saved since the clear. (Taking it as empty
    /// also let the module start beside an unfinished clear.) Now that start stops, and the marker stays.
    @Test(.timeLimit(.minutes(1))) func aStartThatCannotListTheModulesFolderStopsAndKeepsTheMarker() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try await populate(try await workspace(root), fixture)
        let blocker = Mutex<URL?>(nil)
        defer { Self.unlock(blocker) }
        try await stuckClear(root, clock: Self.wallClock, locked: { url in blocker.withLock { $0 = url } })
        let savedAfter = StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":20}"#.utf8))
        try await relaunched(root).settingsStorage(for: fixture).save(savedAfter)
        let modulesFolder = modules(root)
        // Write and search only: paths inside still resolve, but the folder can't be listed.
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: modulesFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: modulesFolder.path) }

        await #expect(throws: (any Error).self) { _ = try await relaunched(root).storageRoot(for: fixture) }
        #expect(try markers(root).count == 1, "The stuck clear's marker stays")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: modulesFolder.path)
        _ = try await relaunched(root).storageRoot(for: fixture)
        #expect(try await relaunched(root).settingsStorage(for: fixture).load() == savedAfter, "Rows saved after the clear survive")
        #expect(try clearingLeftovers(root) == 1)
        #expect(try markers(root).count == 1)
    }

    /// ISA-60: when the markers can't be read (here their table is moved away), only finishing a clear needs them. With no
    /// leftover clear the start goes on; with one it stops before deleting anything.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func whenTheMarkersCannotBeReadOnlyAStartWithALeftoverClearStops(leftover: Bool) async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try await populate(try await workspace(root), fixture)
        if leftover {
            try FileManager.default.moveItem(at: modules(root).appendingPathComponent("dev.fixture"), to: modules(root).appendingPathComponent(".clearing-01J0000000000000000000000A-dev.fixture"))
        }
        try SQL.exec(database(root), "ALTER TABLE shell_settings RENAME TO shell_settings_away")

        if leftover {
            await #expect(throws: (any Error).self) { _ = try await relaunched(root).storageRoot(for: fixture) }
            #expect(try clearingLeftovers(root) == 1)
        } else {
            let data = try await relaunched(root).storageRoot(for: fixture)
            #expect(try String(contentsOf: data.appendingPathComponent("notes.txt"), encoding: .utf8) == "precious")
        }
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_settings") == ["dev.fixture"], "Nothing is deleted")
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions") == ["dev.fixture"])
    }

    @Test func clearingAModuleWithNoDataYetJustResetsItsRows() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await workspace.settingsStorage(for: fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data("{}".utf8)))

        try await workspace.clearData(for: fixture)

        #expect(try await workspace.settingsStorage(for: fixture).load() == nil)
    }
}

/// A clock a test moves by hand, so which writes come before or after a clear is exact.
private final class HandClock: Sendable {
    private let value: Mutex<Int64>
    init(_ start: Int64) { value = Mutex(start) }
    func set(_ milliseconds: Int64) { value.withLock { $0 = milliseconds } }
    var now: @Sendable () -> Int64 { { [self] in value.withLock { $0 } } }
}
