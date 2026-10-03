import Foundation
import GRDB
import Testing
import ModuleKit
@testable import NotesModule

/// ISA-73: Notes' v1 to v2 storage step (the `pinned` column), from a file built with the SQL a v1 build ran. The shell's
/// copy, switch and cancellation are proven on the real migrator in the app's `NotesStorageMigrationShellTests`.
struct NotesStorageMigrationTests {
    /// Exactly the SQL a v1 build ran to make `notes.sqlite`, copied as text from the v1 source. Never derived from
    /// `NotesSchema`, so a later change there can't quietly change what "v1 data" means here.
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

    /// The notes the v1 file holds: an empty body, text over several lines with non-ASCII, and the largest timestamps.
    static let savedNotes: [(id: String, body: String, created: Int64, updated: Int64)] = [
        ("01ARZ3NDEKTSV4RRFFQ69G5FAV", "Groceries\nmilk\neggs", 1_790_000_000_000, 1_790_000_005_000),
        ("01BX5ZZKBKACTAV9WEVGEMMVRZ", "", 1_790_000_001_000, 1_790_000_001_000),
        ("01J9Z8Y7X6W5V4T3S2R1Q0P9N8", "Ärger und Straße 🎉\n\n  indented", 1, Int64.max),
    ]

    /// A folder holding a v1 `notes.sqlite` with `savedNotes`, as a v1 build left it.
    static func v1Folder(notes: [(id: String, body: String, created: Int64, updated: Int64)] = savedNotes) throws -> TemporaryFolder {
        let folder = try TemporaryFolder()
        let queue = try DatabaseQueue(path: folder.notesFile.path)
        try queue.write { db in
            try db.execute(sql: frozenV1SQL)
            for note in notes {
                try db.execute(sql: "INSERT INTO notes (id, body, created_at_ms, updated_at_ms) VALUES (?, ?, ?, ?)", arguments: [note.id, note.body, note.created, note.updated])
            }
        }
        try queue.close()
        return folder
    }

    /// What a v1 build leaves when it is killed in the middle of a write: the file, with some of the write's pages already
    /// in it, and the rollback journal beside it holding the pages as they were. Built for real: a v1 file with
    /// `savedNotes`, a tiny page cache so SQLite spills the write into the file before commit, and both files copied
    /// into `into` while the write is still open. The original write is then rolled back. Returns the copied file.
    static func crashedWrite(into folder: URL, from source: TemporaryFolder) throws -> URL {
        struct StopBeforeCommit: Error {}
        let queue = try DatabaseQueue(path: source.notesFile.path)
        defer { try? queue.close() }
        try queue.inDatabase { db in try db.execute(sql: "PRAGMA cache_size = 1; PRAGMA cache_spill = 1") }
        let committed = try Data(contentsOf: source.notesFile)
        let journal = URL(fileURLWithPath: source.notesFile.path + "-journal")
        do {
            try queue.write { db in
                try db.execute(sql: "UPDATE notes SET body = 'half-done ' || hex(randomblob(2000))")
                for index in 0..<500 {
                    try db.execute(sql: "INSERT INTO notes VALUES (?, hex(randomblob(2000)), 1, 1)", arguments: ["HALF\(index)"])
                }
                // The kill: copy both files now, as the disk holds them mid-write.
                try FileManager.default.copyItem(at: source.notesFile, to: folder.appendingPathComponent(NotesSchema.fileName))
                try FileManager.default.copyItem(at: journal, to: folder.appendingPathComponent(NotesSchema.fileName + "-journal"))
                throw StopBeforeCommit()
            }
        } catch is StopBeforeCommit {}
        let crashed = folder.appendingPathComponent(NotesSchema.fileName)
        // Proof the fixture is what it claims: the write reached the file, so only the journal can undo it.
        struct NotACrashedWrite: Error { let fileChanged: Bool; let journalBytes: Int }
        let fileChanged = try Data(contentsOf: crashed) != committed
        let journalBytes = try Data(contentsOf: URL(fileURLWithPath: crashed.path + "-journal")).count
        guard fileChanged, journalBytes > 512 else { throw NotACrashedWrite(fileChanged: fileChanged, journalBytes: journalBytes) }
        return crashed
    }

    private func read<T>(_ file: URL, _ body: (Database) throws -> T) throws -> T {
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read(body)
    }

    private func userVersion(_ file: URL) throws -> Int { try read(file) { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? -1 } }
    private func columns(_ file: URL) throws -> [String] { try read(file) { try $0.columns(in: "notes").map(\.name) } }

    private func rows(_ file: URL) throws -> [[String]] {
        try read(file) { db in
            try Row.fetchAll(db, sql: "SELECT * FROM notes ORDER BY id").map { row in row.columnNames.map { "\($0)=\(row[$0] as DatabaseValue)" } }
        }
    }

    @Test func theDescriptorIsAtVersionTwoAndMigratesFromVersionOne() {
        #expect(NotesModule.descriptor.storageSchemaVersion == 2)
        #expect(NotesSchema.version == 2)
        #expect(NotesModule.storageMigration.oldestSupportedVersion == 1)
    }

    @Test(.timeLimit(.minutes(1))) func everyNoteAndFieldOfAV1FileSurvivesUnpinnedAtVersionTwo() async throws {
        let folder = try Self.v1Folder()

        try await NotesModule.storageMigration.migrate(1, folder.url)
        try await NotesModule.storageMigration.validate(folder.url)

        #expect(try userVersion(folder.notesFile) == 2)
        #expect(try columns(folder.notesFile) == ["id", "body", "created_at_ms", "updated_at_ms", "pinned"])
        let migrated = try read(folder.notesFile) { db in
            try Row.fetchAll(db, sql: "SELECT id, body, created_at_ms, updated_at_ms, pinned FROM notes ORDER BY id")
        }
        #expect(migrated.count == Self.savedNotes.count)
        for (row, saved) in zip(migrated, Self.savedNotes) {
            #expect(row["id"] as String == saved.id)
            #expect(row["body"] as String == saved.body)
            #expect(row["created_at_ms"] as Int64 == saved.created)
            #expect(row["updated_at_ms"] as Int64 == saved.updated)
            #expect(row["pinned"] as Int64 == 0)
        }
        #expect(try read(folder.notesFile) { try $0.indexes(on: "notes").map(\.columns) }.contains(["updated_at_ms"]), "The v1 index is kept")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == [NotesSchema.fileName], "The step closed the file: no journal beside it")
    }

    /// A new file replays the frozen versions, so it has exactly the shape a migrated v1 file has: columns, types,
    /// defaults, NOT NULL, and indexes.
    @Test(.timeLimit(.minutes(1))) func aMigratedFileHasTheSameSchemaAsANewOne() async throws {
        let migrated = try Self.v1Folder(notes: [])
        try await NotesModule.storageMigration.migrate(1, migrated.url)
        let fresh = try TemporaryFolder()
        let repository = SQLiteNotesRepository(directory: fresh.url)
        try await repository.open()
        await repository.close()

        func shape(_ file: URL) throws -> [String] {
            try read(file) { db in
                try Row.fetchAll(db, sql: "PRAGMA table_info(notes)").map { "\($0["name"] as String) \($0["type"] as String) notnull=\($0["notnull"] as Int) default=\(($0["dflt_value"] as String?) ?? "-") pk=\($0["pk"] as Int)" }
                    + (try db.indexes(on: "notes").map { "index \($0.name) \($0.columns)" })
                    + ["user_version \(try Int.fetchOne(db, sql: "PRAGMA user_version") ?? -1)"]
            }
        }
        #expect(try shape(migrated.notesFile) == shape(fresh.notesFile))
        #expect(try shape(fresh.notesFile).contains("pinned INTEGER notnull=1 default=0 pk=0"))
    }

    /// The module starts on the migrated file, lists the notes unpinned, and pins one.
    @Test(.timeLimit(.minutes(1))) func theRepositoryOpensAMigratedFileAndPinsANote() async throws {
        let folder = try Self.v1Folder()
        try await NotesModule.storageMigration.migrate(1, folder.url)
        let repository = SQLiteNotesRepository(directory: folder.url)
        try await repository.open()

        #expect(try await repository.list(sortedBy: .updated).map(\.pinned) == [false, false, false])
        let pinned = try await repository.setPinned(id: "01BX5ZZKBKACTAV9WEVGEMMVRZ", to: true)
        #expect(pinned.pinned)
        #expect(try await repository.list(sortedBy: .updated).first?.id == "01BX5ZZKBKACTAV9WEVGEMMVRZ")
        await repository.close()
    }

    /// A v1 build killed mid-write left the file half-written with its rollback journal beside it. The step rolls the
    /// write back on open and migrates the last committed notes; no journal is left.
    @Test(.timeLimit(.minutes(1))) func aV1FileWithTheJournalOfACrashedWriteMigratesTheCommittedNotes() async throws {
        let source = try Self.v1Folder()
        let folder = try TemporaryFolder()
        let crashed = try Self.crashedWrite(into: folder.url, from: source)

        try await NotesModule.storageMigration.migrate(1, folder.url)
        try await NotesModule.storageMigration.validate(folder.url)

        #expect(try userVersion(crashed) == 2)
        let migrated = try read(crashed) { db in try Row.fetchAll(db, sql: "SELECT id, body, created_at_ms, updated_at_ms, pinned FROM notes ORDER BY id") }
        #expect(migrated.map { $0["id"] as String } == Self.savedNotes.map(\.id), "The half-done inserts are gone")
        #expect(migrated.map { $0["body"] as String } == Self.savedNotes.map(\.body), "The half-done update is undone")
        #expect(migrated.allSatisfy { $0["pinned"] as Int64 == 0 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == [NotesSchema.fileName], "The journal was played back and removed")
    }

    /// The frozen step names the file itself; it must stay the file the store uses.
    @Test func theStepWorksOnTheStoresFile() {
        #expect(NotesSchema.V1ToV2.fileName == NotesSchema.fileName)
    }

    // MARK: Nothing saved yet

    /// A v1 build makes the file on its first start, so a v1 folder with no file means nothing was saved: it stays empty.
    @Test(.timeLimit(.minutes(1))) func anEmptyV1FolderStaysEmptyAndValidates() async throws {
        let folder = try TemporaryFolder()

        try await NotesModule.storageMigration.migrate(1, folder.url)
        try await NotesModule.storageMigration.validate(folder.url)

        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).isEmpty)
    }

    /// A v1 build that crashed right after SQLite made the file, before its schema went in, left an empty file (no
    /// tables, version 0). It holds no notes, so the step and validation leave it as it is, and the start creates the
    /// v2 schema in it, as v1 did.
    @Test(.timeLimit(.minutes(1))) func anEmptyFileLeftByAV1CrashPassesAndTheStartInitializesIt() async throws {
        let folder = try TemporaryFolder()
        try Data().write(to: folder.notesFile)

        try await NotesModule.storageMigration.migrate(1, folder.url)
        try await NotesModule.storageMigration.validate(folder.url)
        #expect(try Data(contentsOf: folder.notesFile).isEmpty)

        let repository = SQLiteNotesRepository(directory: folder.url)
        try await repository.open()
        _ = try await repository.create(body: "works")
        await repository.close()
        #expect(try userVersion(folder.notesFile) == 2)
    }

    // MARK: Failure paths

    /// The column and the version change in one transaction: a step that fails after the change leaves the file at v1,
    /// every note as it was. (The shell runs the step on a copy anyway; this is the step's own guarantee.)
    @Test(.timeLimit(.minutes(1))) func aStepThatFailsPartwayLeavesTheV1FileAsItWas() throws {
        struct FailedPartway: Error {}
        let folder = try Self.v1Folder()
        let before = try rows(folder.notesFile)

        #expect(throws: FailedPartway.self) {
            try NotesSchema.V1ToV2.run(in: folder.url, afterChange: { db in
                // The change is in place at this point, inside the transaction.
                #expect(try db.columns(in: "notes").map(\.name).contains("pinned"))
                throw FailedPartway()
            })
        }

        #expect(try userVersion(folder.notesFile) == 1)
        #expect(try columns(folder.notesFile) == ["id", "body", "created_at_ms", "updated_at_ms"])
        #expect(try rows(folder.notesFile) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == [NotesSchema.fileName])
    }

    /// The step runs only on a v1 file. A file it already migrated, one from a newer build, a damaged v1 file, or bytes
    /// that aren't SQLite throw and are left byte for byte, so running the step twice can't add the column twice.
    @Test(.timeLimit(.minutes(1))) func theStepRefusesAnythingButAV1FileAndLeavesItUntouched() async throws {
        let twice = try Self.v1Folder()
        try await NotesModule.storageMigration.migrate(1, twice.url)
        let migrated = try Data(contentsOf: twice.notesFile)
        await #expect(throws: NotesRepositoryError.unsupportedSchema(found: 2)) { try await NotesModule.storageMigration.migrate(1, twice.url) }
        #expect(try Data(contentsOf: twice.notesFile) == migrated)

        let newer = try TemporaryFolder()
        let queue = try DatabaseQueue(path: newer.notesFile.path)
        try await queue.write { db in
            try db.execute(sql: Self.frozenV1SQL)
            try db.execute(sql: "PRAGMA user_version = 3")
        }
        try queue.close()
        let newerBytes = try Data(contentsOf: newer.notesFile)
        await #expect(throws: NotesRepositoryError.unsupportedSchema(found: 3)) { try await NotesModule.storageMigration.migrate(1, newer.url) }
        #expect(try Data(contentsOf: newer.notesFile) == newerBytes)

        let damaged = try TemporaryFolder()
        let damagedQueue = try DatabaseQueue(path: damaged.notesFile.path)
        try await damagedQueue.write { db in
            try db.execute(sql: "CREATE TABLE notes (id TEXT PRIMARY KEY NOT NULL, body TEXT NOT NULL)")
            try db.execute(sql: "PRAGMA user_version = 1")
        }
        try damagedQueue.close()
        let damagedBytes = try Data(contentsOf: damaged.notesFile)
        await #expect(throws: NotesRepositoryError.damagedSchema) { try await NotesModule.storageMigration.migrate(1, damaged.url) }
        #expect(try Data(contentsOf: damaged.notesFile) == damagedBytes)

        let garbage = try TemporaryFolder()
        let garbageBytes = Data(String(repeating: "not a database ", count: 100).utf8)
        try garbageBytes.write(to: garbage.notesFile)
        await #expect(throws: (any Error).self) { try await NotesModule.storageMigration.migrate(1, garbage.url) }
        #expect(try Data(contentsOf: garbage.notesFile) == garbageBytes)
    }

    /// Validation catches a step that left the file at v1.
    @Test(.timeLimit(.minutes(1))) func validationRejectsAnUnmigratedV1File() async throws {
        let folder = try Self.v1Folder()
        await #expect(throws: NotesRepositoryError.unsupportedSchema(found: 1)) { try await NotesModule.storageMigration.validate(folder.url) }
    }

    /// A future version bump without its step must fail, never pass the data through unchanged.
    @Test(.timeLimit(.minutes(1))) func thereIsNoStepFromVersionTwoYet() async throws {
        let folder = try TemporaryFolder()
        await #expect(throws: NotesRepositoryError.noMigrationStep(from: 2)) { try await NotesModule.storageMigration.migrate(2, folder.url) }
    }
}
