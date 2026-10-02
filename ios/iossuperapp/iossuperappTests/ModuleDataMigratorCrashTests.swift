import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// Module data migrations stopped at every step of the real production order, then relaunched (ISA-36 fault table,
/// `.migrating-` rows M2, M3, M4 and M7).
///
/// `CrashingFileOps` stops the app at each folder step `ModuleDataMigrator` really takes, at each journal write, and at
/// each of the migrator's own `fault` hooks, all on one counter. So a reorder of those steps fails a test. Each sweep
/// counts journal writes once: the migrator-level sweep through `KillAwareMigrationJournal`, the workspace-level sweep
/// through the SQL journal's own checkpoints on the workspace's `files` (never both on one counter).
///
/// The invariant, checked with fresh objects on the same root:
/// - Right after the kill, `data-v1` is still there with the exact bytes and change time the v1 build left. Steps run only
///   on the copy, and nothing removes the original in the launch that migrated.
/// - The kill leaves exactly the state its point predicts: the temp folder until it was removed, `data-v2` once the rename
///   happened, and a `started` row from the insert until the `switched` update.
/// - Every later start succeeds (never `storageUnsupported`), runs on `data-v2`, leaves no `.migrating-` folder and no
///   `started` row, and keeps `data-v1` untouched while it exists.
/// - Once settled, only `data-v2` is left, holding the migrated data, with one `completed` row; an attempt the kill cut
///   short is `failed/interrupted`, and its retry is the completed one.
///
/// Limits (see `CrashingFileOps`): a step is all or nothing, so a partly copied folder is the hand-built
/// `aLeftoverTempFolderFromAPowerLossIsDiscardedAndTheMigrationRedone` in `ModuleDataMigratorTests`. Writes inside the
/// module's own migration step run on the copy through `FileManager` and aren't steps; a kill there is the same as a kill
/// before the next step.
struct ModuleDataMigratorCrashTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    let fixture = ModuleID("dev.fixture")

    private func newRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa36-migrate-\(UUID().uuidString)", isDirectory: true) }

    private func copy(_ template: URL) throws -> URL {
        let root = newRoot()
        try FileManager.default.copyItem(at: template, to: root)
        return root
    }

    /// A step, or a folder name, with the fresh ULID in `.migrating-<id>` left out, so an order can be pinned.
    private static func shape(_ text: String) -> String {
        text.replacing(/\.migrating-[0-9A-Z]{26}/, with: ".migrating-…")
    }

    private static func shape(_ step: FileStep) -> String { shape(step.description) }

    /// Folder names in the module's folder, shaped and sorted.
    private func entries(_ module: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: module.path).map(Self.shape).sorted()
    }

    /// The disk and journal a kill before step `n` of a clean run must leave, read off the clean run's own order.
    private struct Expected {
        let entries: [String]
        let rows: [String]
        /// Whether the attempt the kill cut short stays `started` and is closed as `failed/interrupted` by the next start.
        let interrupted: Bool

        init(killedBefore n: Int, clean: [FileStep]) throws {
            func ran(_ shape: String) throws -> Bool { n > (try #require(clean.firstIndex { ModuleDataMigratorCrashTests.shape($0) == shape })) }
            let renamed = try ran("moveItem data -> data-v2")
            let tempCreated = try ran("createDirectory .migrating-…")
            let tempRemoved = try ran("removeItem .migrating-…")
            let inserted = try ran("checkpoint journal.insertStarted")
            let switched = try ran("checkpoint journal.update.switched")
            entries = (tempCreated && !tempRemoved ? [".migrating-…"] : []) + ["data-v1"] + (renamed ? ["data-v2"] : [])
            rows = !inserted ? [] : [switched ? "switched::1->2" : "started::1->2"]
            interrupted = inserted && !renamed
        }
    }

    // MARK: The migrator on its own: KillAwareMigrationJournal over MemoryMigrationJournal

    /// A store whose only file says which version wrote it. The test's own migration, so this sweep runs in every build.
    private func migrator(_ module: URL, journal: any ModuleMigrationJournal, launch: String, files: FileOps = .live, fault: @escaping @Sendable (ModuleDataMigrator.Step) throws -> Void = { _ in }) -> ModuleDataMigrator {
        var migrator = ModuleDataMigrator(
            moduleFolder: module,
            moduleID: fixture,
            currentVersion: 2,
            migration: ModuleDataMigratorTests.migration(),
            journal: journal,
            // A fresh ID for each attempt, as in the app: a relaunch inserts a new row.
            makeID: { try ULID.new() },
            launchID: launch,
            files: files
        )
        migrator.fault = fault
        return migrator
    }

    private func value(_ module: URL, version: Int) -> String? {
        (try? Data(contentsOf: module.appendingPathComponent("data-v\(version)/value.txt"))).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func memoryRows(_ journal: MemoryMigrationJournal) -> [String] {
        journal.all.map { "\($0.row.state.rawValue):\($0.errorCode ?? ""):\($0.row.fromVersion)->\($0.row.toVersion)" }.sorted()
    }

    /// One launch as the host drives the migrator: prepare, the module starts, the app goes to the background normally.
    /// A throw is the launch dying; nothing after it runs.
    private func migratorLaunch(_ module: URL, journal: any ModuleMigrationJournal, launch: String, files: FileOps = .live, fault: @escaping @Sendable (ModuleDataMigrator.Step) throws -> Void = { _ in }) async throws -> URL {
        let migrator = migrator(module, journal: journal, launch: launch, files: files, fault: fault)
        let active = try await migrator.prepare()
        try migrator.finishAfterStart()
        try migrator.confirm()
        return active
    }

    @Test(.timeLimit(.minutes(1))) func aMigrationKilledAtAnyStepEndsOnOneVersionAfterTheNextLaunches() async throws {
        let template = newRoot()
        defer { try? FileManager.default.removeItem(at: template) }
        let seeded = template.appendingPathComponent("dev.fixture/data-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: seeded, withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: seeded.appendingPathComponent("value.txt"))

        // A clean run numbers the steps and pins their order.
        let cleanRoot = try copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRoot) }
        let clean = CrashingFileOps()
        let cleanModule = cleanRoot.appendingPathComponent("dev.fixture", isDirectory: true)
        _ = try await migratorLaunch(cleanModule, journal: KillAwareMigrationJournal(base: MemoryMigrationJournal(), crash: clean), launch: "launch-1", files: clean.files, fault: { try clean.checkpoint("\($0)") })
        #expect(clean.steps.map(Self.shape) == [
            "createDirectory dev.fixture", "checkpoint journal.insertStarted", "checkpoint afterStartedRow", "createDirectory .migrating-…",
            "copyItem data-v1 -> data", "checkpoint afterCopy", "checkpoint afterSteps", "checkpoint afterValidate", "moveItem data -> data-v2",
            "removeItem .migrating-…", "checkpoint afterRename", "checkpoint journal.update.switched", "checkpoint journal.markConfirmed",
        ])

        for n in 0...clean.steps.count {
            let root = try copy(template)
            defer { try? FileManager.default.removeItem(at: root) }
            let module = root.appendingPathComponent("dev.fixture", isDirectory: true)
            let journal = MemoryMigrationJournal()
            let crash = CrashingFileOps(killBefore: n)
            _ = try? await migratorLaunch(module, journal: KillAwareMigrationJournal(base: journal, crash: crash), launch: "launch-1", files: crash.files, fault: { try crash.checkpoint("\($0)") })
            let run = "killed before step \(n) (\(crash.blocked.first.map(Self.shape) ?? "none"))"
            #expect(crash.tripped == (n < clean.steps.count), "\(run)")

            let expected = try Expected(killedBefore: n, clean: clean.steps)
            #expect(try entries(module) == expected.entries, "\(run)")
            #expect(memoryRows(journal) == expected.rows, "\(run)")
            #expect(value(module, version: 1) == "v1", "\(run)")

            // Two later launches: the first finishes or redoes the migration and confirms it, the second removes data-v1.
            for launch in ["launch-2", "launch-3"] {
                let active = try await migratorLaunch(module, journal: journal, launch: launch)
                #expect(active.lastPathComponent == "data-v2", "\(run) \(launch)")
                #expect(!(try entries(module)).contains(".migrating-…"), "\(run) \(launch)")
            }

            #expect(try entries(module) == ["data-v2"], "\(run)")
            #expect(value(module, version: 2) == "v2", "\(run)")
            #expect(memoryRows(journal) == (expected.interrupted ? ["completed::1->2", "failed:interrupted:1->2"] : ["completed::1->2"]), "\(run)")
        }
    }

    // MARK: Through the workspace, with the fixture's real migration and the SQL journal

    private func workspace(_ root: URL, launch: String, files: FileOps = .live) -> ShellModuleWorkspace {
        ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, launchID: launch, files: files)
    }

    private func database(_ root: URL) -> URL { root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite") }

    private func moduleFolder(_ root: URL) -> URL { root.appendingPathComponent("Accounts/\(Self.workspaceID)/modules/dev.fixture", isDirectory: true) }

    /// Every `dev.fixture` row as `state:error_code:from->to`, sorted (two attempts can start in the same millisecond).
    private func rows(_ root: URL) throws -> [String] {
        try SQL.strings(database(root), "SELECT state || ':' || IFNULL(error_code, '') || ':' || from_schema || '->' || to_schema FROM module_migrations WHERE module_id = 'dev.fixture'").sorted()
    }

    /// An account whose module has only `data-v1` and no migration row. Built once per test and copied for each run.
    private func workspaceTemplate() async throws -> URL {
        let root = newRoot()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { Self.workspaceID })
        _ = try await service.prepare(accountID: "user_server")
        try await service.createPIN(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
        return root
    }

    private struct RemoveFailed: Error {}

    /// M7. A `.migrating-` leftover that can't be removed stops `prepare` with that error before anything else: the
    /// interrupted row isn't repaired and no data folder is touched (pins accidental item 2: the sweep throws, and it runs
    /// before the journal repair). Once the removal works, the next start recovers.
    @Test(.timeLimit(.minutes(1))) func aMigratingLeftoverThatCantBeRemovedStopsPrepareBeforeAnythingElse() async throws {
        let root = try await workspaceTemplate()
        defer { try? FileManager.default.removeItem(at: root) }
        let module = moduleFolder(root)
        let original = module.appendingPathComponent("data-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: original.appendingPathComponent("value.txt"))
        let leftover = module.appendingPathComponent(".migrating-01J0000000000000000000000A/data", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: leftover.appendingPathComponent("value.txt"))
        try SQL.exec(database(root), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('01J0000000000000000000000A', 'dev.fixture', 1, 2, 'started', 1)")
        let descriptor = ModuleDescriptor(id: fixture, displayName: "Fixture", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 2, enabledByDefault: true)
        let failingSweep = FileOps(beforeStep: { step in
            if case let .removeItem(path) = step, (path as NSString).lastPathComponent.hasPrefix(".migrating-") { throw RemoveFailed() }
        })

        await #expect(throws: RemoveFailed.self) {
            try await workspace(root, launch: "launch-2", files: failingSweep).prepareStorage(for: descriptor, migration: ModuleDataMigratorTests.migration())
        }

        #expect(try entries(module) == [Self.shape(".migrating-01J0000000000000000000000A"), "data-v1"])
        #expect(value(module, version: 1) == "v1")
        #expect(try rows(root) == ["started::1->2"], "The repair waits for the sweep")

        let active = try await workspace(root, launch: "launch-3").prepareStorage(for: descriptor, migration: ModuleDataMigratorTests.migration())

        #expect(active.lastPathComponent == "data-v2")
        #expect(try entries(module) == ["data-v1", "data-v2"])
        #expect(value(module, version: 2) == "v2")
        #expect(try rows(root) == ["failed:interrupted:1->2", "switched::1->2"])
    }

    #if FIXTURE_MODULE
    /// The fixture's entry from the compiled registry: its real descriptor (data-v2) and its real migration.
    private func fixtureEntry() throws -> ModuleEntry {
        try #require(AppModules.entries().first { $0.descriptor.id == fixture })
    }

    /// The v1 build's counter file and its last change, which the migration carries over as `updatedAt`.
    static let saved = Data(#"{"count":7}"#.utf8)
    static let savedAt = Date(timeIntervalSince1970: 1_790_000_000)

    /// An account whose fixture has the v1 counter in `data-v1` and no migration row.
    private func fixtureTemplate() async throws -> URL {
        let root = try await workspaceTemplate()
        let original = moduleFolder(root).appendingPathComponent("data-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let file = original.appendingPathComponent("counter.json")
        try Self.saved.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Self.savedAt], ofItemAtPath: file.path)
        return root
    }

    /// `data-v1`, while it exists, still holds exactly what the v1 build left: same bytes, same change time.
    private func expectOriginalUntouched(_ root: URL, _ run: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let original = moduleFolder(root).appendingPathComponent("data-v1", isDirectory: true)
        guard FileManager.default.fileExists(atPath: original.path) else { return }
        let file = original.appendingPathComponent("counter.json")
        #expect(try FileManager.default.contentsOfDirectory(atPath: original.path) == ["counter.json"], "\(run)", sourceLocation: sourceLocation)
        #expect(try Data(contentsOf: file) == Self.saved, "\(run)", sourceLocation: sourceLocation)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == Self.savedAt, "\(run)", sourceLocation: sourceLocation)
    }

    /// The launch that migrates, with the migrator's `fault` hooks on the counter too: the module's lane prepares its
    /// storage, the module starts, and the app goes to the background normally (`storageConfirmed`, the
    /// `journal.markConfirmed` write). It builds the migrator through `migrator(for:)` to reach the hooks, so it skips
    /// `prepareStorage`'s interrupted-clear check, which has nothing to do here. A throw is the launch dying.
    private func migratingLaunch(_ root: URL, _ entry: ModuleEntry, _ crash: CrashingFileOps) async {
        let first = workspace(root, launch: "launch-1", files: crash.files)
        do {
            _ = try await first.migrator(for: entry.descriptor, migration: entry.storageMigration, fault: { try crash.checkpoint("\($0)") }).prepare()
        } catch {
            return
        }
        await first.storageStarted(for: entry.descriptor)
        await first.storageConfirmed(for: entry.descriptor)
    }

    /// A later launch on the real path. With `run`, it also checks the start: never `storageUnsupported` (it throws
    /// nothing at all), `data-v2` active, no temp left, no `started` row, one switched or completed row, and the original
    /// still untouched before the module starts. A killed launch passes no `run`: what it returns means nothing.
    @discardableResult
    private func launch(_ root: URL, _ entry: ModuleEntry, _ id: String, files: FileOps = .live, run: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws -> URL {
        let next = workspace(root, launch: id, files: files)
        let active = try await next.prepareStorage(for: entry.descriptor, migration: entry.storageMigration)
        if let run {
            let comment = "\(run), \(id)"
            #expect(active.lastPathComponent == "data-v2", "\(comment)", sourceLocation: sourceLocation)
            #expect(!(try entries(moduleFolder(root))).contains { $0.hasPrefix(".migrating-") }, "\(comment)", sourceLocation: sourceLocation)
            let rows = try rows(root)
            #expect(!rows.contains { $0.hasPrefix("started:") }, "\(comment): \(rows)", sourceLocation: sourceLocation)
            #expect(rows.filter { $0 == "switched::1->2" || $0 == "completed::1->2" }.count == 1, "\(comment): \(rows)", sourceLocation: sourceLocation)
            try expectOriginalUntouched(root, comment, sourceLocation: sourceLocation)
        }
        await next.storageStarted(for: entry.descriptor)
        await next.storageConfirmed(for: entry.descriptor)
        return active
    }

    /// Settled: only `data-v2`, holding the migrated counter, and one `completed` row; every other attempt was cut short
    /// by a kill and is `failed/interrupted`.
    private func expectSettled(_ root: URL, _ run: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let module = moduleFolder(root)
        #expect(try entries(module) == ["data-v2"], "\(run)", sourceLocation: sourceLocation)
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: module.appendingPathComponent("data-v2/counter.json"))) as? [String: Int64]
        #expect(record == ["count": 7, "updatedAt": 1_790_000_000_000], "\(run)", sourceLocation: sourceLocation)
        let rows = try rows(root)
        #expect(rows.filter { $0 == "completed::1->2" }.count == 1, "\(run): \(rows)", sourceLocation: sourceLocation)
        #expect(rows.allSatisfy { $0 == "completed::1->2" || $0 == "failed:interrupted:1->2" }, "\(run): \(rows)", sourceLocation: sourceLocation)
    }

    /// The fixture's v1 counter migrates in a launch killed at each step (M2: during the copy or the steps; M3: after the
    /// rename, before the temp is removed; M4: after the temp is removed, before `switched`; and before `markConfirmed`
    /// when the app goes to the background). Two later launches always end on `data-v2` with one `completed` row.
    @Test(.timeLimit(.minutes(1))) func theFixturesMigrationKilledAtAnyStepEndsOnOneVersionAfterTheNextLaunches() async throws {
        let entry = try fixtureEntry()
        #expect(entry.descriptor.storageSchemaVersion == 2)
        let template = try await fixtureTemplate()
        defer { try? FileManager.default.removeItem(at: template) }

        let cleanRoot = try copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRoot) }
        let clean = CrashingFileOps()
        await migratingLaunch(cleanRoot, entry, clean)
        #expect(clean.steps.map(Self.shape) == [
            "createDirectory modules", "createDirectory dev.fixture", "checkpoint journal.insertStarted", "checkpoint afterStartedRow",
            "createDirectory .migrating-…", "copyItem data-v1 -> data", "checkpoint afterCopy", "checkpoint afterSteps", "checkpoint afterValidate",
            "moveItem data -> data-v2", "removeItem .migrating-…", "checkpoint afterRename", "checkpoint journal.update.switched",
            // storageStarted, then storageConfirmed: each builds a migrator, which makes sure `modules` exists.
            "createDirectory modules", "createDirectory modules", "checkpoint journal.markConfirmed",
        ])

        var killPoints: Set<String> = []
        for n in 0...clean.steps.count {
            let root = try copy(template)
            defer { try? FileManager.default.removeItem(at: root) }
            let crash = CrashingFileOps(killBefore: n)
            await migratingLaunch(root, entry, crash)
            let run = "killed before step \(n) (\(crash.blocked.first.map(Self.shape) ?? "none"))"
            #expect(crash.tripped == (n < clean.steps.count), "\(run)")
            if let point = crash.blocked.first { killPoints.insert(Self.shape(point)) }

            let expected = try Expected(killedBefore: n, clean: clean.steps)
            #expect(try entries(moduleFolder(root)) == expected.entries, "\(run)")
            #expect(try rows(root) == expected.rows, "\(run)")
            #expect(FileManager.default.fileExists(atPath: moduleFolder(root).appendingPathComponent("data-v1").path), "\(run)")
            try expectOriginalUntouched(root, run)

            try await launch(root, entry, "launch-2", run: run)
            try await launch(root, entry, "launch-3", run: run)

            try expectSettled(root, run)
            #expect(try rows(root) == (expected.interrupted ? ["completed::1->2", "failed:interrupted:1->2"] : ["completed::1->2"]), "\(run)")
        }
        // The journal writes an earlier review found no test reached are real kill points.
        #expect(killPoints.isSuperset(of: ["checkpoint journal.insertStarted", "checkpoint journal.update.switched", "checkpoint journal.markConfirmed"]))
    }

    /// The next launch can die too, at any of its own steps: the temp sweep, the `failed/interrupted` repair, the redone
    /// migration, the `switched` pairing, the confirmation, and the removal of `data-v1` with its `completed` update.
    /// Two launches after that still end on `data-v2` with one `completed` row.
    @Test(.timeLimit(.minutes(1))) func aNextLaunchKilledAtAnyStepStillEndsOnOneVersion() async throws {
        let entry = try fixtureEntry()
        let template = try await fixtureTemplate()
        defer { try? FileManager.default.removeItem(at: template) }
        let cleanRoot = try copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRoot) }
        let clean = CrashingFileOps()
        await migratingLaunch(cleanRoot, entry, clean)

        var recoverySteps: Set<String> = []
        for n in 0...clean.steps.count {
            // A clean next launch from this crash state numbers its steps.
            let probeRoot = try copy(template)
            defer { try? FileManager.default.removeItem(at: probeRoot) }
            await migratingLaunch(probeRoot, entry, CrashingFileOps(killBefore: n))
            let probe = CrashingFileOps()
            try await launch(probeRoot, entry, "launch-2", files: probe.files, run: "probe n=\(n)")
            recoverySteps.formUnion(probe.steps.map(Self.shape))

            for m in 0...probe.steps.count {
                let root = try copy(template)
                defer { try? FileManager.default.removeItem(at: root) }
                await migratingLaunch(root, entry, CrashingFileOps(killBefore: n))
                let crash = CrashingFileOps(killBefore: m)
                _ = try? await launch(root, entry, "launch-2", files: crash.files)
                let run = "migration killed before step \(n), next launch killed before step \(m) (\(crash.blocked.first.map(Self.shape) ?? "none"))"
                try expectOriginalUntouched(root, run)

                try await launch(root, entry, "launch-3", run: run)
                try await launch(root, entry, "launch-4", run: run)

                try expectSettled(root, run)
            }
        }
        // The recovery paths really ran under the sweep.
        #expect(recoverySteps.isSuperset(of: [
            "removeItem .migrating-…", "checkpoint journal.update.failed", "checkpoint journal.insertStarted", "checkpoint journal.update.switched",
            "checkpoint journal.markConfirmed", "removeItem data-v1", "checkpoint journal.update.completed",
        ]), "\(recoverySteps.sorted())")
    }
    #endif
}
