import Foundation
import GRDB
import Synchronization
import SwiftUI
import Testing
import UIKit
import ModuleKit
import ModuleHost
import NotesModule
@testable import iossuperapp

/// ISA-73: Notes' v1 to v2 storage migration (the `pinned` column) on the real `ModuleDataMigrator`, the real journal,
/// and real files, using the entry the app registers. The v1 file is built from the SQL a v1 build ran, copied here as
/// text; the files are read with GRDB directly, so these tests see exactly what is on disk.
@MainActor struct NotesStorageMigrationShellTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    let id = NotesModule.descriptor.id

    /// Exactly the SQL a v1 build ran to make `notes.sqlite`. Never derived from Notes' code.
    static let frozenV1SQL = """
        CREATE TABLE notes (
            id TEXT PRIMARY KEY NOT NULL,
            body TEXT NOT NULL,
            created_at_ms INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL
        );
        CREATE INDEX notes_updated_at ON notes(updated_at_ms);
        PRAGMA user_version = 1;
        """

    static let savedNotes: [(id: String, body: String, created: Int64, updated: Int64)] = [
        ("01ARZ3NDEKTSV4RRFFQ69G5FAV", "Groceries\nmilk\neggs", 1_790_000_000_000, 1_790_000_005_000),
        ("01BX5ZZKBKACTAV9WEVGEMMVRZ", "Trip plan", 1_790_000_001_000, 1_790_000_001_000),
    ]

    /// Every row as "id|body|created|updated|pinned", the way the v2 file must hold the v1 notes.
    static let expectedV2Rows = savedNotes.map { "\($0.id)|\($0.body)|\($0.created)|\($0.updated)|0" }

    struct Fault: Error {}

    /// The entry the app registers, so these tests also prove the app hands the host Notes' migration.
    private func entry() throws -> ModuleEntry {
        try #require(AppModules.shippedEntries().first { $0.descriptor.id == id })
    }

    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa73-\(UUID().uuidString)", isDirectory: true) }

    private func workspace(_ root: URL, launch: String = "launch-1") async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { Self.workspaceID })
        if (try? await service.rememberedAccount(accountID: "user_a")) == nil {
            _ = try await service.prepare(accountID: "user_a")
            try await service.createPIN(accountID: "user_a", workspaceID: Self.workspaceID, pin: "004286")
        }
        return ShellModuleWorkspace(rootURL: root, accountID: "user_a", workspaceID: Self.workspaceID, launchID: launch)
    }

    private func moduleFolder(_ root: URL) -> URL {
        WorkspaceLayout.directory(root: root, workspaceID: Self.workspaceID).appendingPathComponent("modules/core.notes", isDirectory: true)
    }

    private func notesFile(_ root: URL, version: Int) -> URL {
        moduleFolder(root).appendingPathComponent("data-v\(version)/notes.sqlite")
    }

    /// Leaves `data-v<version>/notes.sqlite` as a build at that version would have: v1's frozen schema and `savedNotes`,
    /// with `user_version` set to `version`. Returns the file.
    @discardableResult
    private func seed(_ root: URL, version: Int = 1) throws -> URL {
        let file = notesFile(root, version: version)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: file.path)
        try queue.write { db in
            try db.execute(sql: Self.frozenV1SQL)
            for note in Self.savedNotes {
                try db.execute(sql: "INSERT INTO notes (id, body, created_at_ms, updated_at_ms) VALUES (?, ?, ?, ?)", arguments: [note.id, note.body, note.created, note.updated])
            }
            try db.execute(sql: "PRAGMA user_version = \(version)")
        }
        try queue.close()
        return file
    }

    /// Leaves `data-v1` as a v1 build killed mid-write would: `notes.sqlite` with some of the write's pages already in it,
    /// and `notes.sqlite-journal` beside it holding the pages as they were. Built for real: a committed v1 file with
    /// `savedNotes` elsewhere, a tiny page cache so SQLite spills the write into the file before commit, and both files
    /// copied into `data-v1` while the write is open. Returns the copied file.
    private func seedCrashedWrite(_ root: URL) throws -> URL {
        struct StopBeforeCommit: Error {}
        struct NotACrashedWrite: Error {}
        let source = try seed(root, version: 1)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let committedFile = staging.appendingPathComponent("notes.sqlite")
        try FileManager.default.moveItem(at: source, to: committedFile)
        let committed = try Data(contentsOf: committedFile)
        let queue = try DatabaseQueue(path: committedFile.path)
        defer { try? queue.close() }
        try queue.inDatabase { db in try db.execute(sql: "PRAGMA cache_size = 1; PRAGMA cache_spill = 1") }
        do {
            try queue.write { db in
                try db.execute(sql: "UPDATE notes SET body = 'half-done ' || hex(randomblob(2000))")
                for index in 0..<500 {
                    try db.execute(sql: "INSERT INTO notes VALUES (?, hex(randomblob(2000)), 1, 1)", arguments: ["HALF\(index)"])
                }
                // The kill: copy both files now, as the disk holds them mid-write.
                try FileManager.default.copyItem(at: committedFile, to: source)
                try FileManager.default.copyItem(at: URL(fileURLWithPath: committedFile.path + "-journal"), to: URL(fileURLWithPath: source.path + "-journal"))
                throw StopBeforeCommit()
            }
        } catch is StopBeforeCommit {}
        // Proof the fixture is what it claims: the write reached the file, so only the journal can undo it.
        guard try Data(contentsOf: source) != committed, FileManager.default.fileExists(atPath: source.path + "-journal") else { throw NotACrashedWrite() }
        return source
    }

    private func rows(_ file: URL) throws -> [String] {
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT id, body, created_at_ms, updated_at_ms, pinned FROM notes ORDER BY id").map { row in
                "\(row["id"] as String)|\(row["body"] as String)|\(row["created_at_ms"] as Int64)|\(row["updated_at_ms"] as Int64)|\(row["pinned"] as Int64)"
            }
        }
    }

    private func userVersion(_ file: URL) throws -> Int {
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? -1 }
    }

    private func entries(_ root: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: moduleFolder(root).path))
    }

    private func states(_ root: URL) throws -> [String] {
        try SQL.strings(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "SELECT state || ':' || from_schema || '->' || to_schema FROM module_migrations WHERE module_id = 'core.notes' ORDER BY started_at_ms, migration_id")
    }

    /// The steps a migration was asked to run, in order.
    final class StepLog: Sendable {
        private let steps = Mutex<[Int]>([])
        var all: [Int] { steps.withLock { $0 } }
        func append(_ version: Int) { steps.withLock { $0.append(version) } }
    }

    /// Notes' real migration, recording each step it is asked to run.
    private func recording(_ migration: ModuleStorageMigration, _ log: StepLog) -> ModuleStorageMigration {
        ModuleStorageMigration(oldestSupportedVersion: migration.oldestSupportedVersion, migrate: { version, directory in
            log.append(version)
            try await migration.migrate(version, directory)
        }, validate: migration.validate)
    }

    // MARK: The migrator

    @Test(.timeLimit(.minutes(1))) func aV1NotesFolderMigratesToV2AndTheOriginalWaitsForCleanup() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let entry = try entry()
        let original = try seed(root)
        let saved = try Data(contentsOf: original)

        let url = try await workspace.prepareStorage(for: entry.descriptor, migration: entry.storageMigration)

        #expect(url.lastPathComponent == "data-v2")
        let migrated = url.appendingPathComponent("notes.sqlite")
        #expect(try rows(migrated) == Self.expectedV2Rows, "Every note and field, unpinned")
        #expect(try userVersion(migrated) == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.path) == ["notes.sqlite"], "The step and validation closed the file")
        #expect(try Data(contentsOf: original) == saved, "data-v1 stays as it was until Notes has run on data-v2")
        #expect(try entries(root) == ["data-v1", "data-v2"])
        #expect(try states(root) == ["switched:1->2"])
    }

    /// A v1 build killed mid-write left `notes.sqlite-journal` beside a half-written file. The shell copies both, the step
    /// opens the copy (SQLite plays the journal back), and data-v2 holds the last committed notes, unpinned, at version
    /// 2, with no journal. data-v1 keeps both files exactly as they were.
    @Test(.timeLimit(.minutes(1))) func aV1FolderWithTheJournalOfACrashedWriteMigratesTheCommittedNotes() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let entry = try entry()
        let original = try seedCrashedWrite(root)
        let originalJournal = URL(fileURLWithPath: original.path + "-journal")
        let saved = try Data(contentsOf: original)
        let savedJournal = try Data(contentsOf: originalJournal)

        let url = try await workspace.prepareStorage(for: entry.descriptor, migration: entry.storageMigration)

        let migrated = url.appendingPathComponent("notes.sqlite")
        #expect(try rows(migrated) == Self.expectedV2Rows, "The half-done write is rolled back; every committed note, unpinned")
        #expect(try userVersion(migrated) == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.path) == ["notes.sqlite"], "The journal was played back and removed")
        #expect(try Data(contentsOf: original) == saved, "data-v1 stays as it was")
        #expect(try Data(contentsOf: originalJournal) == savedJournal)
        #expect(try states(root) == ["switched:1->2"])
    }

    /// A step that fails partway (here after the real step changed the copy) fails the migration and leaves data-v1 byte
    /// for byte; the next start migrates it as if nothing had happened.
    @Test(.timeLimit(.minutes(1))) func aStepThatFailsPartwayLeavesDataV1AndTheNextStartMigrates() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let entry = try entry()
        let real = try #require(entry.storageMigration)
        let original = try seed(root)
        let saved = try Data(contentsOf: original)
        let failing = ModuleStorageMigration(oldestSupportedVersion: real.oldestSupportedVersion, migrate: { version, directory in
            try await real.migrate(version, directory)
            throw Fault()
        }, validate: real.validate)

        await #expect(throws: ModuleFailure(.storageMigrationFailed)) { try await workspace.prepareStorage(for: entry.descriptor, migration: failing) }
        #expect(try entries(root) == ["data-v1"], "No data-v2 and no temporary copy")
        #expect(try Data(contentsOf: original) == saved)

        // The same after validation passed, just before the switch.
        let afterValidate = try workspace.migrator(for: entry.descriptor, migration: real) { if $0 == .afterValidate { throw Fault() } }
        await #expect(throws: ModuleFailure(.storageMigrationFailed)) { try await afterValidate.prepare() }
        #expect(try entries(root) == ["data-v1"])
        #expect(try Data(contentsOf: original) == saved)

        let url = try await workspace.prepareStorage(for: entry.descriptor, migration: real)
        #expect(try rows(url.appendingPathComponent("notes.sqlite")) == Self.expectedV2Rows)
        // Rows can start in the same millisecond, so their order isn't fixed.
        #expect(try states(root).sorted() == ["failed:1->2", "failed:1->2", "switched:1->2"])
    }

    /// Stopping Notes cancels its migration between steps: before the step (after the copy) or after it (before the
    /// switch). Either way data-v1 stays as it was, nothing else is left, and the next start migrates.
    @Test(.timeLimit(.minutes(1)), arguments: [ModuleDataMigrator.Step.afterCopy, .afterSteps])
    func cancellingBetweenStepsLeavesDataV1AndTheNextStartMigrates(at step: ModuleDataMigrator.Step) async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let entry = try entry()
        let original = try seed(root)
        let saved = try Data(contentsOf: original)
        let log = StepLog()
        // The fault runs on the migration's own task, so this cancels it exactly at `step`, as a stop would.
        let migrator = try workspace.migrator(for: entry.descriptor, migration: recording(try #require(entry.storageMigration), log)) {
            if $0 == step { withUnsafeCurrentTask { $0?.cancel() } }
        }

        let running = Task { try await migrator.prepare() }

        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(log.all == (step == .afterCopy ? [] : [1]), "Cancelled before the step, or after it")
        #expect(try entries(root) == ["data-v1"])
        #expect(try Data(contentsOf: original) == saved)
        #expect(try states(root) == ["failed:1->2"])

        let url = try await workspace.prepareStorage(for: entry.descriptor, migration: entry.storageMigration)
        #expect(try rows(url.appendingPathComponent("notes.sqlite")) == Self.expectedV2Rows)
    }

    /// Notes data from a newer build is refused and left exactly as it was.
    @Test(.timeLimit(.minutes(1))) func dataNewerThanV2IsRefusedUntouched() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let entry = try entry()
        let newer = try seed(root, version: 3)
        let saved = try Data(contentsOf: newer)
        let log = StepLog()
        let migration = recording(try #require(entry.storageMigration), log)

        await #expect(throws: ModuleFailure(.storageUnsupported)) { try await workspace.prepareStorage(for: entry.descriptor, migration: migration) }

        #expect(log.all.isEmpty)
        #expect(try entries(root) == ["data-v3"])
        #expect(try Data(contentsOf: newer) == saved)
        #expect(try states(root).isEmpty)
    }

    /// Once data-v2 exists, the next start uses it and never runs the step again: running it twice can't happen. (The
    /// step itself refuses a v2 file too; see NotesStorageMigrationTests.)
    @Test(.timeLimit(.minutes(1))) func aSecondStartUsesDataV2AndNeverRunsTheStepAgain() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let entry = try entry()
        try seed(root)
        let log = StepLog()
        let migration = recording(try #require(entry.storageMigration), log)
        let first = try await workspace.prepareStorage(for: entry.descriptor, migration: migration)
        let migrated = try Data(contentsOf: first.appendingPathComponent("notes.sqlite"))

        let later = try await self.workspace(root, launch: "launch-2")
        let second = try await later.prepareStorage(for: entry.descriptor, migration: migration)

        #expect(second == first)
        #expect(log.all == [1], "The step ran once")
        #expect(try Data(contentsOf: second.appendingPathComponent("notes.sqlite")) == migrated)
        #expect(try states(root) == ["switched:1->2"])
    }

    // MARK: Through the host

    /// A real `ModuleHost` on the real workspace: Notes' v1 folder migrates on start, Notes starts on data-v2, and its
    /// screen opens a migrated note from a `note:<ulid>` destination.
    @Test(.timeLimit(.minutes(1))) func aV1NotesFolderMigratesOnStartAndNotesThenWorks() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try await workspace(root)
        let original = try seed(root)
        let saved = try Data(contentsOf: original)
        let host = ModuleHost(registry: try ModuleRegistry(AppModules.shippedEntries()))

        await host.start(in: account)

        var ready = false
        for _ in 0..<3_000 where !ready {
            ready = host.health(id) == .ready
            if !ready { try? await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(ready, "Health: \(String(describing: host.health(id)))")
        #expect(try rows(notesFile(root, version: 2)) == Self.expectedV2Rows)
        #expect(try Data(contentsOf: original) == saved, "data-v1 waits for cleanup")
        #expect(try states(root) == ["switched:1->2"])

        let noteID = Self.savedNotes[0].id
        #expect(await host.open(id, destination: "note:\(noteID)"))
        let session = try #require(host.session(for: id))
        let module = try #require(host.module(id))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: module.makeRootView(session: session))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        var shown = false
        for _ in 0..<3_000 where !shown {
            shown = textViews(in: window).contains { $0.text == Self.savedNotes[0].body }
            if !shown { try? await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(shown, "The editor shows the migrated note")
        await host.stopAll()
    }

    /// Every `UITextView` under `view`: SwiftUI's `TextEditor` is one, so this reads what the Notes editor shows.
    private func textViews(in view: UIView) -> [UITextView] {
        ((view as? UITextView).map { [$0] } ?? []) + view.subviews.flatMap { textViews(in: $0) }
    }
}
