import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// Clear Data stopped at every step of the real production order, then relaunched (ISA-36 fault table, Clear rows).
///
/// Unlike the hand-built crash states in `ShellModuleClearDataTests`, these tests let `CrashingFileOps` stop the app at
/// each step `clearData` really takes, so a reorder of those steps fails a test. `beforeClearingRows` is wired to the
/// double's `checkpoint`, which puts a kill point between the first rename and the database write: the ISA-23 boundary.
///
/// The invariant, checked after the next launch with fresh objects on the same root:
/// - The module either has its old data, settings, session and migration row, or an empty folder, no settings, no
///   session, and its migration row closed as `failed/cleared`. Never empty data with old rows (the ISA-23 bug), and never
///   old data with no rows.
/// - Which one depends only on whether the first rename happened: from then on, the next start finishes the clear.
/// - No `.clearing-` or `.deleted-` folder is left, and both modules start.
/// - The other module is never touched.
///
/// Limits (see `CrashingFileOps`): reads tell the truth after the kill. The next launch's sweep also stops the app at
/// `ModuleDataMigrator`'s folder steps, which go through the workspace's `files`; `ModuleDataMigratorCrashTests` covers
/// those on their own.
struct ShellModuleClearCrashTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    /// What the cleared module looks like before the clear.
    enum Scenario: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// One `data-v1` folder and a `completed` migration row.
        case settled
        /// A migration whose rename into `data-v2` finished, but its row still says `started` (fault table row M4).
        /// The next launch, if the module wasn't cleared, switches the row: a journal write that is a kill point too.
        case midMigration

        var testDescription: String { rawValue }

        var version: Int { self == .settled ? 1 : 2 }

        var fixture: ModuleDescriptor {
            ModuleDescriptor(id: ModuleID("dev.fixture"), displayName: "Fixture", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: version, enabledByDefault: true)
        }

        /// The fixture's folders and migration row after the next launch when nothing was cleared.
        var intactFolders: [String] { self == .settled ? ["data-v1"] : ["data-v1", "data-v2"] }
        var intactRow: String { self == .settled ? "dev.fixture:completed:" : "dev.fixture:switched:" }
    }

    enum Outcome: String { case cleared, intact }

    let other = ModuleDescriptor(id: ModuleID("dev.other"), displayName: "Other", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)

    private func newRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa36-clear-\(UUID().uuidString)", isDirectory: true) }

    private func database(_ root: URL) -> URL { root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite") }

    private func modules(_ root: URL) -> URL { root.appendingPathComponent("Accounts/\(Self.workspaceID)/modules", isDirectory: true) }

    private func workspace(_ root: URL, files: FileOps = .live, beforeClearingRows: @escaping @Sendable () throws -> Void = {}) -> ShellModuleWorkspace {
        ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID, beforeClearingRows: beforeClearingRows, files: files)
    }

    /// A workspace in which both modules have data, a setting, an open session, and a migration row. Built once per test
    /// and copied for each run; every database connection is closed by then, so a copy is a consistent snapshot.
    private func template(_ scenario: Scenario) async throws -> URL {
        let root = newRoot()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { Self.workspaceID })
        _ = try await service.prepare(accountID: "user_server")
        try await service.createPIN(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
        let setUp = workspace(root)
        // Both modules start on data-v1; the mid-migration fixture then gets the data-v2 its migration renamed in.
        let firstVersion = ModuleDescriptor(id: scenario.fixture.id, displayName: "Fixture", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
        for descriptor in [firstVersion, other] {
            let data = try await setUp.storageRoot(for: descriptor)
            try Data("precious".utf8).write(to: data.appendingPathComponent("notes.txt"))
            try await setUp.settingsStorage(for: descriptor).save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":10}"#.utf8)))
            _ = try await setUp.sessions.openOrReuse(for: descriptor.id)
        }
        try SQL.exec(database(root), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('m-other', 'dev.other', 0, 1, 'completed', 1)")
        switch scenario {
        case .settled:
            try SQL.exec(database(root), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('m-fixture', 'dev.fixture', 0, 1, 'completed', 1)")
        case .midMigration:
            let migrated = modules(root).appendingPathComponent("dev.fixture/data-v2", isDirectory: true)
            try FileManager.default.createDirectory(at: migrated, withIntermediateDirectories: false)
            try Data("precious".utf8).write(to: migrated.appendingPathComponent("notes.txt"))
            try SQL.exec(database(root), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('m-fixture', 'dev.fixture', 1, 2, 'started', 1)")
        }
        return root
    }

    private func copy(_ template: URL) throws -> URL {
        let root = newRoot()
        try FileManager.default.copyItem(at: template, to: root)
        return root
    }

    /// Clear Data with every step, including the hook between the first rename and the rows, on `crash`'s counter.
    private func clear(_ root: URL, _ scenario: Scenario, _ crash: CrashingFileOps) async {
        _ = try? await workspace(root, files: crash.files, beforeClearingRows: { try crash.checkpoint("beforeClearingRows") }).clearData(for: scenario.fixture)
    }

    /// What a real next launch runs: each module's lane prepares its storage, the module starts, and the lane reports the
    /// start. The other module's lane goes first, so it is the one that meets a `.deleted-` leftover (any lane sweeps it)
    /// and a `.clearing-` one (which waits for the fixture's own lane). A throw is the launch dying; nothing after it runs.
    private func launch(_ root: URL, _ scenario: Scenario, files: FileOps = .live) async throws {
        let next = workspace(root, files: files)
        for descriptor in [other, scenario.fixture] {
            _ = try await next.prepareStorage(for: descriptor, migration: nil)
            await next.storageStarted(for: descriptor)
        }
    }

    /// A step with the fresh ULID in a marked name left out, so the order of a clean run can be pinned.
    private static func shape(_ step: FileStep) -> String {
        step.description.replacing(/\.(clearing|deleted)-[0-9A-Z]{26}-dev\.fixture/) { match in ".\(match.output.1)-…" }
    }

    private static func isClearingRename(_ step: FileStep) -> Bool {
        guard case let .moveItem(_, to) = step else { return false }
        return (to as NSString).lastPathComponent.hasPrefix(ShellModuleWorkspace.clearingPrefix)
    }

    private func text(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The invariant after a launch: whole or undone, nothing left over, the other module untouched.
    private func expectOutcome(_ root: URL, _ scenario: Scenario, _ outcome: Outcome, _ run: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let comment = Comment(rawValue: "\(scenario) \(run): expected \(outcome)")
        let fixtureFolder = modules(root).appendingPathComponent("dev.fixture", isDirectory: true)
        let active = fixtureFolder.appendingPathComponent("data-v\(scenario.version)", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root).path).sorted() == ["dev.fixture", "dev.other"], comment, sourceLocation: sourceLocation)
        let settings = try SQL.strings(database(root), "SELECT module_id FROM module_settings ORDER BY module_id")
        let sessions = try SQL.strings(database(root), "SELECT module_id FROM module_sessions ORDER BY module_id")
        let rows = try SQL.strings(database(root), "SELECT module_id || ':' || state || ':' || IFNULL(error_code, '') FROM module_migrations ORDER BY module_id")
        switch outcome {
        case .cleared:
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixtureFolder.path) == ["data-v\(scenario.version)"], comment, sourceLocation: sourceLocation)
            #expect(try FileManager.default.contentsOfDirectory(atPath: active.path).isEmpty, comment, sourceLocation: sourceLocation)
            #expect(settings == ["dev.other"], comment, sourceLocation: sourceLocation)
            #expect(sessions == ["dev.other"], comment, sourceLocation: sourceLocation)
            #expect(rows == ["dev.fixture:failed:cleared", "dev.other:completed:"], comment, sourceLocation: sourceLocation)
        case .intact:
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixtureFolder.path).sorted() == scenario.intactFolders, comment, sourceLocation: sourceLocation)
            #expect(text(active.appendingPathComponent("notes.txt")) == "precious", comment, sourceLocation: sourceLocation)
            #expect(settings == ["dev.fixture", "dev.other"], comment, sourceLocation: sourceLocation)
            #expect(sessions == ["dev.fixture", "dev.other"], comment, sourceLocation: sourceLocation)
            #expect(rows == [scenario.intactRow, "dev.other:completed:"], comment, sourceLocation: sourceLocation)
        }
        #expect(text(modules(root).appendingPathComponent("dev.other/data-v1/notes.txt")) == "precious", comment, sourceLocation: sourceLocation)
        // A clear's marker (ISA-60) lives only while its `.clearing-` folder does, and none is left.
        #expect(try markers(root).isEmpty, comment, sourceLocation: sourceLocation)
    }

    private func markers(_ root: URL) throws -> [String] {
        try SQL.strings(database(root), "SELECT substr(key, 14) FROM shell_settings WHERE key GLOB 'module_clear.*' ORDER BY key")
    }

    /// Once recovered, the clear is over for good: a setting saved afterwards survives the next launch.
    /// `ShellModuleClearDataTests` covers the same promise for a `.clearing-` folder whose rename keeps failing (ISA-60).
    private func expectNoLaterWipe(_ root: URL, _ scenario: Scenario, _ run: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let saved = StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":99}"#.utf8))
        try await workspace(root).settingsStorage(for: scenario.fixture).save(saved)
        try await launch(root, scenario)
        #expect(try await workspace(root).settingsStorage(for: scenario.fixture).load() == saved, Comment(rawValue: "\(scenario) \(run)"), sourceLocation: sourceLocation)
    }

    /// The exhaustive sweep, with fault table rows C1 (kill after the rename), C4 (after the rows), C5 (after the
    /// `.deleted-` rename) and C9 (kill around the first rename: a rename is atomic, so it either happened or it didn't,
    /// which are the runs before and after step 0).
    @Test(.timeLimit(.minutes(1)), arguments: Scenario.allCases)
    func aClearKilledAtAnyStepIsWholeOrUndoneAfterTheNextLaunch(_ scenario: Scenario) async throws {
        let template = try await template(scenario)
        defer { try? FileManager.default.removeItem(at: template) }

        // A clean run numbers the steps and pins their order.
        let cleanRoot = try copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRoot) }
        let clean = CrashingFileOps()
        await clear(cleanRoot, scenario, clean)
        #expect(clean.steps.map(Self.shape) == ["moveItem dev.fixture -> .clearing-…", "checkpoint beforeClearingRows", "moveItem .clearing-… -> .deleted-…", "removeItem .deleted-…", "checkpoint forgetClearMarkers"])
        let renamed = try #require(clean.steps.firstIndex(where: Self.isClearingRename))

        for n in 0...clean.steps.count {
            let root = try copy(template)
            defer { try? FileManager.default.removeItem(at: root) }
            let crash = CrashingFileOps(killBefore: n)
            await clear(root, scenario, crash)
            #expect(crash.tripped == (n < clean.steps.count))

            try await launch(root, scenario)

            let run = "killed before step \(n) (\(crash.blocked.first.map(Self.shape) ?? "none"))"
            try expectOutcome(root, scenario, n > renamed ? .cleared : .intact, run)
            try await expectNoLaterWipe(root, scenario, run)
        }
    }

    /// The next launch can die too, at any of its own steps, including the rows it deletes again and the journal row it
    /// switches. The launch after that still ends whole or undone.
    @Test(.timeLimit(.minutes(1)), arguments: Scenario.allCases)
    func aNextLaunchKilledAtAnyStepStillEndsWholeOrUndone(_ scenario: Scenario) async throws {
        let template = try await template(scenario)
        defer { try? FileManager.default.removeItem(at: template) }
        let cleanRoot = try copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRoot) }
        let clean = CrashingFileOps()
        await clear(cleanRoot, scenario, clean)
        let renamed = try #require(clean.steps.firstIndex(where: Self.isClearingRename))

        for n in 0...clean.steps.count {
            // A clean next launch from this crash state numbers its steps.
            let probeRoot = try copy(template)
            defer { try? FileManager.default.removeItem(at: probeRoot) }
            await clear(probeRoot, scenario, CrashingFileOps(killBefore: n))
            // A `.clearing-` folder with no marker (ISA-60) means its rows never committed, so the next launch clears them.
            let leftClears = try FileManager.default.contentsOfDirectory(atPath: modules(probeRoot).path).compactMap(ShellModuleWorkspace.clearID(named:))
            let leftMarkers = try markers(probeRoot)
            let leftUnmarkedClearing = !Set(leftClears).subtracting(leftMarkers).isEmpty
            let probe = CrashingFileOps()
            try await launch(probeRoot, scenario, files: probe.files)
            // The seams this step added are really on the launch's path.
            #expect(probe.steps.contains(.checkpoint("finishInterruptedClears.deleteShellRows")) == leftUnmarkedClearing, "\(scenario) n=\(n)")
            // A marker goes after its folder is discarded, or as a leak a kill left before its removal.
            #expect(probe.steps.contains(.checkpoint("forgetClearMarkers")) == (!leftClears.isEmpty || !leftMarkers.isEmpty), "\(scenario) n=\(n)")
            if scenario == .midMigration && n <= renamed {
                #expect(probe.steps.contains(.checkpoint("journal.update.switched")), "\(scenario) n=\(n)")
            }

            for m in 0...probe.steps.count {
                let root = try copy(template)
                defer { try? FileManager.default.removeItem(at: root) }
                await clear(root, scenario, CrashingFileOps(killBefore: n))
                let crash = CrashingFileOps(killBefore: m)
                try? await launch(root, scenario, files: crash.files)

                try await launch(root, scenario)

                let run = "clear killed before step \(n), next launch killed before step \(m) (\(crash.blocked.first.map(Self.shape) ?? "none"))"
                try expectOutcome(root, scenario, n > renamed ? .cleared : .intact, run)
            }
        }
    }

    private struct RowsFailed: Error {}
    private struct MoveBackFailed: Error {}

    /// C3. The rows fail, and moving the folder back fails too. The user sees the error, yet `.clearing-…` stays, so the
    /// next start finishes the clear: the data goes even though the clear reported failure (documented in `clearData`).
    @Test(.timeLimit(.minutes(1)))
    func whenTheRowsFailAndTheMoveBackFailsTheNextStartFinishesTheClear() async throws {
        let scenario = Scenario.settled
        let template = try await template(scenario)
        defer { try? FileManager.default.removeItem(at: template) }
        let root = try copy(template)
        defer { try? FileManager.default.removeItem(at: root) }
        let failingMoveBack = FileOps(beforeStep: { step in
            if case let .moveItem(from, to) = step, (from as NSString).lastPathComponent.hasPrefix(ShellModuleWorkspace.clearingPrefix), (to as NSString).lastPathComponent == "dev.fixture" {
                throw MoveBackFailed()
            }
        })

        await #expect(throws: RowsFailed.self) {
            try await workspace(root, files: failingMoveBack, beforeClearingRows: { throw RowsFailed() }).clearData(for: scenario.fixture)
        }

        // Right after the failure: the folder is still marked, and the rows are all there.
        let names = try FileManager.default.contentsOfDirectory(atPath: modules(root).path)
        #expect(names.filter { $0.hasPrefix(ShellModuleWorkspace.clearingPrefix) }.count == 1)
        #expect(!names.contains("dev.fixture"))
        #expect(try SQL.strings(database(root), "SELECT module_id FROM module_settings ORDER BY module_id") == ["dev.fixture", "dev.other"])

        try await launch(root, scenario)

        try expectOutcome(root, scenario, .cleared, "after C3")
        try await expectNoLaterWipe(root, scenario, "after C3")
    }
}
