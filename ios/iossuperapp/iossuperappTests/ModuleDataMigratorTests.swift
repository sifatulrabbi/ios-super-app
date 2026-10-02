import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// Module data migrations on real files and the real journal, following the ISA-8 decision table.
struct ModuleDataMigratorTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let otherWorkspaceID = "01BX5ZZKBKACTAV9WEVGEMMVRZ"
    let fixture = ModuleID("dev.fixture")

    /// A store whose only file says which version wrote it; each step rewrites it for the next version.
    static func migration(oldest: Int = 1, failAt: Int? = nil, validates: Bool = true, blocksUntilCancelled: Bool = false) -> ModuleStorageMigration {
        ModuleStorageMigration(oldestSupportedVersion: oldest, migrate: { version, directory in
            // A long step that honors cancellation, like a real module copying a big store.
            while blocksUntilCancelled { try await Task.sleep(for: .milliseconds(5)) }
            if version == failAt { throw StepFailed() }
            try Data("v\(version + 1)".utf8).write(to: directory.appendingPathComponent("value.txt"))
        }, validate: { directory in
            guard validates, (try? Data(contentsOf: directory.appendingPathComponent("value.txt"))) != nil else { throw StepFailed() }
        })
    }
    struct StepFailed: Error {}

    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa22-\(UUID().uuidString)", isDirectory: true) }

    private func workspace(_ root: URL, accountID: String = "user_server", workspaceID: String = workspaceID, launch: String = "launch-1") async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
        if (try? await service.rememberedAccount(accountID: accountID)) == nil {
            _ = try await service.prepare(accountID: accountID)
            try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        }
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID, launchID: launch)
    }

    private func descriptor(_ version: Int) -> ModuleDescriptor {
        ModuleDescriptor(id: fixture, displayName: "Fixture", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: version, enabledByDefault: true)
    }

    private func moduleFolder(_ root: URL, workspaceID: String = workspaceID) -> URL {
        root.appendingPathComponent("Accounts/\(workspaceID)/modules/dev.fixture", isDirectory: true)
    }

    /// Leaves `data-v<version>` holding "v<version>", as an older build would have.
    private func seed(_ root: URL, version: Int, workspaceID: String = workspaceID) throws {
        let folder = moduleFolder(root, workspaceID: workspaceID).appendingPathComponent("data-v\(version)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("v\(version)".utf8).write(to: folder.appendingPathComponent("value.txt"))
    }

    private func value(_ root: URL, version: Int) -> String? {
        (try? Data(contentsOf: moduleFolder(root).appendingPathComponent("data-v\(version)/value.txt"))).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func entries(_ root: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: moduleFolder(root).path))
    }

    private func states(_ root: URL) throws -> [String] {
        try SQL.strings(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "SELECT state || ':' || from_schema || '->' || to_schema FROM module_migrations ORDER BY started_at_ms, migration_id")
    }

    @Test func aModuleWithNoDataGetsAnEmptyCurrentFolder() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)

        let url = try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration())

        #expect(url.lastPathComponent == "data-v2")
        #expect(try entries(root) == ["data-v2"])
        #expect(try states(root).isEmpty)
    }

    @Test func migratesAcrossSeveralVersionsOnACopyAndKeepsTheOriginalUntilTheModuleStarts() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)

        let url = try await workspace.prepareStorage(for: descriptor(3), migration: Self.migration())

        #expect(url.lastPathComponent == "data-v3")
        #expect(value(root, version: 3) == "v3")
        #expect(value(root, version: 1) == "v1", "The original is untouched until the module has started")
        #expect(try entries(root) == ["data-v1", "data-v3"])
        #expect(try states(root) == ["switched:1->3"])

        // A start proves little about the data, so the original stays...
        await workspace.storageStarted(for: descriptor(3))
        #expect(try entries(root) == ["data-v1", "data-v3"])

        // ...until the app went to the background normally with the module running on the copy...
        await workspace.storageConfirmed(for: descriptor(3))
        await workspace.storageStarted(for: descriptor(3))
        #expect(try entries(root) == ["data-v1", "data-v3"], "Not in the launch that confirmed it")

        // ...and the module starts in a later launch.
        let later = try await self.workspace(root, launch: "launch-2")
        _ = try await later.prepareStorage(for: descriptor(3), migration: Self.migration())
        await later.storageStarted(for: descriptor(3))

        #expect(try entries(root) == ["data-v3"])
        #expect(try states(root) == ["completed:1->3"])
    }

    /// Found in the third ISA-22 review: a crash after every start used to delete the old copy on the second launch.
    @Test func aCrashLoopNeverConfirmsSoTheOldCopyStays() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await workspace(root, launch: "launch-1")
        try seed(root, version: 1)
        _ = try await first.prepareStorage(for: descriptor(2), migration: Self.migration())
        await first.storageStarted(for: descriptor(2))

        // Launches 2 and 3 each start the module and crash before ever going to the background.
        for launch in ["launch-2", "launch-3"] {
            let crashing = try await workspace(root, launch: launch)
            _ = try await crashing.prepareStorage(for: descriptor(2), migration: Self.migration())
            await crashing.storageStarted(for: descriptor(2))
        }

        #expect(value(root, version: 1) == "v1")
    }

    @Test func aSwitchedRowWhoseTargetFolderIsMissingNeverDeletesAnything() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root, launch: "launch-2")
        try seed(root, version: 1)
        // Claims 1 -> 2 was switched and confirmed, but data-v2 is gone. Only data-v1 holds data.
        try SQL.exec(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms, switched_launch, confirmed_launch) VALUES ('01J0000000000000000000000A', 'dev.fixture', 1, 2, 'switched', 1, 'launch-1', 'launch-1')")

        await workspace.storageStarted(for: descriptor(2))

        #expect(value(root, version: 1) == "v1", "No folder is removed when the copy it was replaced by is missing")
    }

    @Test func aSwitchedRowWithNoLaunchRecordedNeverCleansUp() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root, launch: "launch-2")
        try seed(root, version: 1)
        try seed(root, version: 2)
        try SQL.exec(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('01J0000000000000000000000A', 'dev.fixture', 1, 2, 'switched', 1)")

        await workspace.storageStarted(for: descriptor(2))

        #expect(try entries(root) == ["data-v1", "data-v2"])
    }

    /// Found in the ISA-22 data-safety review: a stale switched row could have made the cleanup delete the folder in use.
    @Test func aSwitchedRowForAnotherVersionNeverDeletesTheFolderInUse() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root, launch: "launch-2")
        try seed(root, version: 2)
        // Left by a newer build: 2 -> 3, whose data-v3 is gone. This build reads data-v2.
        try SQL.exec(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms, switched_launch) VALUES ('01J0000000000000000000000A', 'dev.fixture', 2, 3, 'switched', 1, 'launch-1')")

        _ = try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration())
        await workspace.storageStarted(for: descriptor(2))

        #expect(value(root, version: 2) == "v2", "The folder in use is never deleted")
        #expect(try states(root) == ["failed:2->3"], "The stale row is closed")
    }

    /// Power loss after `completed` was recorded but before the old folder went: the pair still resolves, and cleanup finishes.
    @Test func bothFoldersWithACompletedRowResolveToTheNewOneAndFinishCleanup() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root, launch: "launch-3")
        try seed(root, version: 1)
        try seed(root, version: 2)
        try SQL.exec(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms, switched_launch, confirmed_launch) VALUES ('01J0000000000000000000000A', 'dev.fixture', 1, 2, 'completed', 1, 'launch-1', 'launch-1')")

        let url = try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration())
        await workspace.storageStarted(for: descriptor(2))

        #expect(url.lastPathComponent == "data-v2")
        #expect(try entries(root) == ["data-v2"])
        #expect(try states(root) == ["completed:1->2"])
    }

    @Test func bothFoldersWithOnlyAFailedRowStayReportedAndKept() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)
        try seed(root, version: 2)
        try SQL.exec(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('01J0000000000000000000000A', 'dev.fixture', 1, 2, 'failed', 1)")

        await #expect(throws: ModuleFailure(.storageUnsupported)) { try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration()) }
        #expect(try entries(root) == ["data-v1", "data-v2"])
    }

    /// A start that fails on the migrated copy must not cost the original: the next start still finds both.
    @Test func withoutASuccessfulStartTheOriginalStays() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)
        _ = try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration())

        let again = try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration())

        #expect(again.lastPathComponent == "data-v2")
        #expect(value(root, version: 1) == "v1")
        #expect(try states(root) == ["switched:1->2"])
    }

    @Test(arguments: [ModuleDataMigrator.Step.afterStartedRow, .afterCopy, .afterSteps, .afterValidate])
    func aFailureBeforeTheRenameLeavesOnlyTheOriginalAndARetrySucceeds(at step: ModuleDataMigrator.Step) async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)
        struct Fault: Error {}
        let failing = try workspace.migrator(for: descriptor(2), migration: Self.migration()) { if $0 == step { throw Fault() } }

        await #expect(throws: ModuleFailure(.storageMigrationFailed)) { try await failing.prepare() }

        #expect(try entries(root) == ["data-v1"], "No temp folder and no data-v2 left behind")
        #expect(value(root, version: 1) == "v1")
        #expect(try states(root) == ["failed:1->2"])
        _ = try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration())
        #expect(value(root, version: 2) == "v2")
    }

    @Test func aKillRightAfterTheRenameIsRecoveredByTheNextStart() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)
        struct Killed: Error {}
        let killed = try workspace.migrator(for: descriptor(2), migration: Self.migration()) { if $0 == .afterRename { throw Killed() } }
        await #expect(throws: Killed.self) { try await killed.prepare() }
        #expect(try states(root) == ["started:1->2"], "The rename landed but the journal never heard")

        let url = try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration())

        #expect(url.lastPathComponent == "data-v2")
        #expect(value(root, version: 2) == "v2")
        #expect(value(root, version: 1) == "v1")
        #expect(try states(root) == ["switched:1->2"])
    }

    /// ISA-36 fault table, row M3. Kill after the rename into `data-v2`, before the emptied `.migrating-` folder was removed
    /// and before the row was marked `switched`: both data folders, an empty temp, and a `started` row. The next start
    /// sweeps the temp, pairs the folders through the row, and runs on `data-v2` with `data-v1` kept.
    @Test(.timeLimit(.minutes(1))) func aKillAfterTheRenameBeforeTheTempIsRemovedIsRecoveredByTheNextStart() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await workspace(root)
        try seed(root, version: 1)
        try seed(root, version: 2)
        try FileManager.default.createDirectory(at: moduleFolder(root).appendingPathComponent(".migrating-01J0000000000000000000000A", isDirectory: true), withIntermediateDirectories: true)
        try SQL.exec(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('01J0000000000000000000000A', 'dev.fixture', 1, 2, 'started', 1)")

        let url = try await workspace(root, launch: "launch-2").prepareStorage(for: descriptor(2), migration: Self.migration())

        #expect(url.lastPathComponent == "data-v2")
        #expect(try entries(root) == ["data-v1", "data-v2"], "The temp is gone; the original waits for cleanup")
        #expect(value(root, version: 2) == "v2")
        #expect(value(root, version: 1) == "v1")
        #expect(try states(root) == ["switched:1->2"])
    }

    /// Power loss mid-copy: a temp folder and a `started` row with no target. The temp is discarded and the migration redone.
    @Test func aLeftoverTempFolderFromAPowerLossIsDiscardedAndTheMigrationRedone() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)
        let temp = moduleFolder(root).appendingPathComponent(".migrating-01J0000000000000000000000A/data", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: temp.appendingPathComponent("value.txt"))
        try SQL.exec(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('01J0000000000000000000000A', 'dev.fixture', 1, 2, 'started', 1)")

        _ = try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration())

        #expect(value(root, version: 2) == "v2")
        #expect(try entries(root) == ["data-v1", "data-v2"])
        #expect(try states(root).first == "failed:1->2", "The interrupted attempt is recorded as such")
    }

    @Test func twoDataFoldersWithNoMigrationToExplainThemAreReportedAndKept() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)
        try seed(root, version: 2)

        await #expect(throws: ModuleFailure(.storageUnsupported)) { try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration()) }
        #expect(try entries(root) == ["data-v1", "data-v2"])
    }

    @Test func dataFromANewerBuildIsReportedAndKept() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 5)

        await #expect(throws: ModuleFailure(.storageUnsupported)) { try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration()) }
        #expect(value(root, version: 5) == "v5")
    }

    @Test func dataOlderThanTheOldestSupportedVersionOrWithNoMigrationIsReportedAndKept() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)

        await #expect(throws: ModuleFailure(.storageUnsupported)) { try await workspace.prepareStorage(for: descriptor(3), migration: Self.migration(oldest: 2)) }
        await #expect(throws: ModuleFailure(.storageUnsupported)) { try await workspace.prepareStorage(for: descriptor(3), migration: nil) }
        #expect(try entries(root) == ["data-v1"])
    }

    @Test func aFailingStepOrValidationKeepsTheOriginal() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)

        await #expect(throws: ModuleFailure(.storageMigrationFailed)) { try await workspace.prepareStorage(for: descriptor(3), migration: Self.migration(failAt: 2)) }
        await #expect(throws: ModuleFailure(.storageMigrationFailed)) { try await workspace.prepareStorage(for: descriptor(3), migration: Self.migration(validates: false)) }

        #expect(try entries(root) == ["data-v1"])
        #expect(value(root, version: 1) == "v1")
    }

    @Test func cancellingMidMigrationKeepsTheOriginalAndLeavesNoTemp() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 1)

        let running = Task { try await workspace.prepareStorage(for: descriptor(2), migration: Self.migration(blocksUntilCancelled: true)) }
        try await Task.sleep(for: .milliseconds(50))
        running.cancel()

        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(try entries(root) == ["data-v1"])
        #expect(try states(root) == ["failed:1->2"])
    }

    @Test func twoAccountsWithTheSameModuleMigrateIndependently() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await workspace(root)
        let second = try await workspace(root, accountID: "user_other", workspaceID: Self.otherWorkspaceID)
        try seed(root, version: 1)
        try seed(root, version: 1, workspaceID: Self.otherWorkspaceID)

        _ = try await first.prepareStorage(for: descriptor(2), migration: Self.migration())
        await first.storageConfirmed(for: descriptor(2))
        let firstLater = try await workspace(root, launch: "launch-2")
        await firstLater.storageStarted(for: descriptor(2))

        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: moduleFolder(root, workspaceID: Self.otherWorkspaceID).path)) == ["data-v1"], "The other account's data is untouched")
        _ = try await second.prepareStorage(for: descriptor(2), migration: Self.migration())
        #expect((try? Data(contentsOf: moduleFolder(root, workspaceID: Self.otherWorkspaceID).appendingPathComponent("data-v2/value.txt"))) == Data("v2".utf8))
    }

    @Test func tempFoldersAreNeverTakenForData() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try seed(root, version: 2)
        try FileManager.default.createDirectory(at: moduleFolder(root).appendingPathComponent(".migrating-x"), withIntermediateDirectories: true)

        let url = try await workspace.prepareStorage(for: descriptor(2), migration: nil)

        #expect(url.lastPathComponent == "data-v2")
        #expect(try entries(root) == ["data-v2"])
    }

    // MARK: The fixture's real migration (ISA-46), as the app registers it

    #if FIXTURE_MODULE
    /// The fixture's entry from the compiled registry, so these tests also prove the app hands the host its migration.
    private func fixtureEntry() throws -> ModuleEntry {
        try #require(AppModules.entries().first { $0.descriptor.id == fixture })
    }

    /// When the seeded v1 counter last changed; the step carries it over as `updatedAt`.
    static let fixtureSavedAt = Date(timeIntervalSince1970: 1_790_000_000)

    /// Leaves `data-v1/counter.json` holding `bytes`, last changed at `fixtureSavedAt`, as a v1 build would have.
    private func seedFixtureCounter(_ root: URL, _ bytes: Data) throws -> URL {
        let folder = moduleFolder(root).appendingPathComponent("data-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("counter.json")
        try bytes.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Self.fixtureSavedAt], ofItemAtPath: file.path)
        return file
    }

    private func migratedFixtureCounter(_ url: URL) throws -> Data {
        try Data(contentsOf: url.appendingPathComponent("counter.json"))
    }

    @Test(.timeLimit(.minutes(1))) func theFixturesV1CounterMigratesToV2AndTheOriginalWaitsForCleanup() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let entry = try fixtureEntry()
        let saved = Data(#"{"count":7}"#.utf8)
        let original = try seedFixtureCounter(root, saved)

        let url = try await workspace.prepareStorage(for: entry.descriptor, migration: entry.storageMigration)

        #expect(url.lastPathComponent == "data-v2")
        let record = try #require(try JSONSerialization.jsonObject(with: migratedFixtureCounter(url)) as? [String: Any])
        #expect(record["count"] as? Int == 7)
        // The step runs on the migrator's copy, so this proves the change time survives its real `copyItem`.
        #expect(record["updatedAt"] as? Int64 == 1_790_000_000_000)
        #expect(try Data(contentsOf: original) == saved, "data-v1 stays as it was until the module has run on data-v2")
        #expect(try states(root) == ["switched:1->2"])
    }

    /// A migration that fails after its step and runs again on the next start produces the same record, change time included.
    @Test(.timeLimit(.minutes(1))) func aRerunOfTheFixturesMigrationAfterAFailureWritesTheSameRecord() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let entry = try fixtureEntry()
        let saved = Data(#"{"count":7}"#.utf8)
        let original = try seedFixtureCounter(root, saved)
        struct Fault: Error {}
        let failing = try workspace.migrator(for: entry.descriptor, migration: entry.storageMigration) { if $0 == .afterSteps { throw Fault() } }

        await #expect(throws: ModuleFailure(.storageMigrationFailed)) { try await failing.prepare() }
        #expect(try entries(root) == ["data-v1"])
        #expect(try Data(contentsOf: original) == saved)

        let url = try await workspace.prepareStorage(for: entry.descriptor, migration: entry.storageMigration)
        // Compared decoded: JSONEncoder doesn't promise a key order.
        #expect(try JSONSerialization.jsonObject(with: migratedFixtureCounter(url)) as? [String: Int64] == ["count": 7, "updatedAt": 1_790_000_000_000])
        // Both rows can start in the same millisecond, so their order isn't fixed.
        #expect(try states(root).sorted() == ["failed:1->2", "switched:1->2"])
    }

    @Test(.timeLimit(.minutes(1))) func aCorruptFixtureCounterFailsTheMigrationAndStaysInPlace() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let entry = try fixtureEntry()
        let corrupt = Data("not json".utf8)
        let original = try seedFixtureCounter(root, corrupt)

        await #expect(throws: ModuleFailure(.storageMigrationFailed)) { try await workspace.prepareStorage(for: entry.descriptor, migration: entry.storageMigration) }

        #expect(try entries(root) == ["data-v1"])
        #expect(try Data(contentsOf: original) == corrupt)
        #expect(try states(root) == ["failed:1->2"])
    }
    #endif
}
