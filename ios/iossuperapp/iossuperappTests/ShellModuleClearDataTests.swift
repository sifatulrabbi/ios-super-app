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

    private func workspace(_ root: URL, accountID: String = "user_server", workspaceID: String = workspaceID) async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
        _ = try await service.prepare(accountID: accountID)
        try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID)
    }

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

    /// What step (2) does, in one transaction.
    private func deleteRowsAsTheClearDoes(_ root: URL, _ id: String) throws {
        try SQL.exec(database(root), "BEGIN; DELETE FROM module_settings WHERE module_id = '\(id)'; DELETE FROM module_sessions WHERE module_id = '\(id)'; UPDATE module_migrations SET state = 'failed', error_code = 'cleared' WHERE module_id = '\(id)'; COMMIT;")
    }

    private static let clearingPrefix = ShellModuleWorkspace.clearingPrefix
    private static let deletedPrefix = ShellModuleWorkspace.deletedPrefix

    private func relaunched(_ root: URL) -> ShellModuleWorkspace {
        ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID)
    }

    /// C4. Kill after the rows were deleted, before the `.deleted-` rename: the module's next start deletes the rows again
    /// (a no-op the second time) and removes the folder.
    @Test(.timeLimit(.minutes(1))) func aKillAfterTheRowsBeforeTheSecondRenameIsFinishedBeforeTheModuleStarts() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await populate(workspace, fixture)
        try await populate(workspace, other)
        try SQL.exec(database(root), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('m1', 'dev.fixture', 1, 2, 'completed', 1)")
        try FileManager.default.moveItem(at: modules(root).appendingPathComponent("dev.fixture"), to: modules(root).appendingPathComponent(".clearing-01J0000000000000000000000A-dev.fixture"))
        try deleteRowsAsTheClearDoes(root, "dev.fixture")

        let fresh = try await relaunched(root).storageRoot(for: fixture)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path).sorted() == ["dev.fixture", "dev.other"])
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_settings") == ["dev.other"])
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

    /// C6. Characterization of TODAY's behavior, which ISA-60 will change (ISA-36 design note, accidental difference 5).
    /// When the `.clearing-` to `.deleted-` rename keeps failing, `clearData` still reports success and `.clearing-…`
    /// stays. Every later start of that module then deletes its settings and sessions again, including ones saved after
    /// the clear. Files in the new data folder are not touched. Once the rename works, the next start finishes the clear
    /// for good. When ISA-60 lands, this test flips from pinning the wipe to guarding against it.
    @Test(.timeLimit(.minutes(1))) func todayAStuckClearingFolderWipesTheModulesNewSettingsOnEveryStartUntilISA60() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try await populate(workspace, fixture)
        let modulesFolder = modules(root)
        let blocker = Mutex<URL?>(nil)
        defer {
            if let locked = blocker.withLock({ $0 }) { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        }
        // Runs after step (1), so the `.clearing-` name, with its fresh ULID, is known.
        let clearing = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, beforeClearingRows: {
            let locked = try Self.blockTheDeletedRename(in: modulesFolder)
            blocker.withLock { $0 = locked }
        })

        try await clearing.clearData(for: fixture)

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: modulesFolder.path)
        #expect(leftovers.filter { $0.hasPrefix(Self.clearingPrefix) }.count == 1, "The clear reported success but `.clearing-…` stays")
        #expect(try await workspace.settingsStorage(for: fixture).load() == nil)

        // Next launch: the module starts on an empty folder, and the person saves a setting and some data.
        let firstStart = try await relaunched(root).storageRoot(for: fixture)
        #expect(try FileManager.default.contentsOfDirectory(atPath: firstStart.path).isEmpty)
        try Data("new".utf8).write(to: firstStart.appendingPathComponent("notes.txt"))
        try await relaunched(root).settingsStorage(for: fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":20}"#.utf8)))
        _ = try await relaunched(root).sessions.openOrReuse(for: fixture.id)

        // The launch after: the stuck `.clearing-…` is "finished" again, which wipes the rows saved since the clear.
        let secondStart = try await relaunched(root).storageRoot(for: fixture)
        #expect(try await relaunched(root).settingsStorage(for: fixture).load() == nil, "ISA-60: settings saved after the clear are wiped")
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_sessions").isEmpty, "ISA-60: so are sessions")
        #expect(try String(contentsOf: secondStart.appendingPathComponent("notes.txt"), encoding: .utf8) == "new", "Files are not touched")
        #expect(try FileManager.default.contentsOfDirectory(atPath: modulesFolder.path).filter { $0.hasPrefix(Self.clearingPrefix) }.count == 1)

        // Once the rename can work again, one more start finishes the clear for good.
        let locked = try #require(blocker.withLock { $0 })
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        _ = try await relaunched(root).storageRoot(for: fixture)
        #expect(try FileManager.default.contentsOfDirectory(atPath: modulesFolder.path) == ["dev.fixture"])
        try await relaunched(root).settingsStorage(for: fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":30}"#.utf8)))
        _ = try await relaunched(root).storageRoot(for: fixture)
        #expect(try await relaunched(root).settingsStorage(for: fixture).load()?.payload == Data(#"{"step":30}"#.utf8), "Settings saved after that survive")
        #expect(try String(contentsOf: firstStart.appendingPathComponent("notes.txt"), encoding: .utf8) == "new")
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
