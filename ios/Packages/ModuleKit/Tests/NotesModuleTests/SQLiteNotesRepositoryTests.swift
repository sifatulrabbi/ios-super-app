import Foundation
import GRDB
import Synchronization
import Testing
import ModuleKit
@testable import NotesModule

/// The SQLite adapter on real files in a temporary folder.
struct SQLiteNotesRepositoryTests {
    /// A clock the test moves by hand, so the order of changes is exact.
    final class Clock: Sendable {
        private let value = Mutex<Int64>(1_000)
        func advance(by step: Int64 = 1) { value.withLock { $0 += step } }
        var now: @Sendable () -> Int64 { { [self] in value.withLock { $0 } } }
    }

    private func repository(_ folder: TemporaryFolder, clock: Clock = Clock()) -> SQLiteNotesRepository {
        SQLiteNotesRepository(directory: folder.url, now: clock.now)
    }

    private func userVersion(_ file: URL) throws -> Int {
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? -1 }
    }

    /// Writes a SQLite file with this `user_version` (and a table, so it isn't taken for an empty file).
    private func writeDatabase(_ file: URL, userVersion: Int) throws {
        let queue = try DatabaseQueue(path: file.path)
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE notes (id TEXT PRIMARY KEY NOT NULL, body TEXT NOT NULL, created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL)")
            try db.execute(sql: "PRAGMA user_version = \(userVersion)")
        }
        try queue.close()
    }

    @Test func theFileVersionIsTheDescriptorsStorageVersion() {
        #expect(NotesSchema.version == NotesModule.descriptor.storageSchemaVersion)
    }

    // MARK: Open and close

    @Test(.timeLimit(.minutes(1))) func openCreatesTheFileWithTheSchemaAndTheCurrentVersion() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        #expect(!FileManager.default.fileExists(atPath: folder.notesFile.path), "init touches no files")

        try await repository.open()
        await repository.close()

        #expect(try userVersion(folder.notesFile) == 1)
        let queue = try DatabaseQueue(path: folder.notesFile.path)
        defer { try? queue.close() }
        let columns = try await queue.read { db in try db.columns(in: "notes").map(\.name) }
        #expect(columns == ["id", "body", "created_at_ms", "updated_at_ms"])
        let indexes = try await queue.read { db in try db.indexes(on: "notes").map(\.columns) }
        #expect(indexes.contains(["updated_at_ms"]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == [NotesSchema.fileName], "Only the database file: no journal or WAL file beside it")
    }

    @Test(.timeLimit(.minutes(1))) func callsBeforeOpenThrowNotOpenAndAfterCloseThrowClosed() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        await #expect(throws: NotesRepositoryError.notOpen) { try await repository.list(sortedBy: .updated) }

        try await repository.open()
        try await repository.open() // repeat while open is fine
        await repository.close()
        await repository.close()

        await #expect(throws: NotesRepositoryError.closed) { try await repository.list(sortedBy: .updated) }
        await #expect(throws: NotesRepositoryError.closed) { try await repository.create(body: "late") }
        await #expect(throws: NotesRepositoryError.closed) { try await repository.open() }
    }

    /// `stop()` can't throw, so a close that fails is reported, by the error's type only, and the store still refuses
    /// every later call.
    @Test(.timeLimit(.minutes(1))) func aCloseThatFailsIsReportedByTypeOnlyAndLaterCallsStillThrowClosed() async throws {
        struct CloseFailed: Error { let detail = "body=private note text" }
        let folder = try TemporaryFolder()
        let reported = Mutex<[String]>([])
        let repository = SQLiteNotesRepository(
            directory: folder.url,
            closeDatabase: { _ in throw CloseFailed() },
            reportCloseFailure: { error in reported.withLock { $0.append(SQLiteNotesRepository.closeFailureMessage(error)) } }
        )
        try await repository.open()

        await repository.close()

        #expect(reported.withLock { $0 } == ["Notes could not close its database: CloseFailed"])
        #expect(!reported.withLock { $0 }.joined().contains("private note text"))
        await #expect(throws: NotesRepositoryError.closed) { try await repository.list(sortedBy: .updated) }
        await #expect(throws: NotesRepositoryError.closed) { try await repository.create(body: "late") }
        await repository.close()
        #expect(reported.withLock { $0 }.count == 1, "A repeated close has nothing left to close")
    }

    @Test(.timeLimit(.minutes(1))) func closeWithoutOpenIsSafeAndCreatesNothing() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        await repository.close()
        #expect(!FileManager.default.fileExists(atPath: folder.notesFile.path))
    }

    // MARK: Schema version

    /// The version check: a file from a newer (or unknown) schema fails the open, and its bytes are left exactly as they
    /// were, for a later build to read.
    @Test(.timeLimit(.minutes(1))) func aFileWithAnotherUserVersionFailsToOpenAndIsNotRewritten() async throws {
        let folder = try TemporaryFolder()
        try writeDatabase(folder.notesFile, userVersion: 2)
        let before = try Data(contentsOf: folder.notesFile)

        await #expect(throws: NotesRepositoryError.unsupportedSchema(found: 2)) { try await repository(folder).open() }

        #expect(try Data(contentsOf: folder.notesFile) == before)
    }

    /// Version 0 with tables is someone else's file, not an empty one: refused, not written over.
    @Test(.timeLimit(.minutes(1))) func aVersionZeroFileWithTablesIsRefusedNotInitialized() async throws {
        let folder = try TemporaryFolder()
        try writeDatabase(folder.notesFile, userVersion: 0)
        let before = try Data(contentsOf: folder.notesFile)

        await #expect(throws: NotesRepositoryError.unsupportedSchema(found: 0)) { try await repository(folder).open() }

        #expect(try Data(contentsOf: folder.notesFile) == before)
    }

    /// ISA-69 review: the right version is not enough; a v1 file with no `notes` table is refused, not written to.
    @Test(.timeLimit(.minutes(1))) func aVersionOneFileWithoutTheNotesTableIsRefusedAndLeftAlone() async throws {
        let folder = try TemporaryFolder()
        let queue = try DatabaseQueue(path: folder.notesFile.path)
        try await queue.write { db in
            try db.execute(sql: "CREATE TABLE something_else (x INTEGER)")
            try db.execute(sql: "PRAGMA user_version = 1")
        }
        try queue.close()
        let before = try Data(contentsOf: folder.notesFile)

        await #expect(throws: NotesRepositoryError.damagedSchema) { try await repository(folder).open() }
        await #expect(throws: NotesRepositoryError.damagedSchema) { try await NotesModule.storageMigration.validate(folder.url) }

        #expect(try Data(contentsOf: folder.notesFile) == before)
    }

    /// A v1 `notes` table missing a column is refused too.
    @Test(.timeLimit(.minutes(1))) func aVersionOneFileWithAColumnMissingIsRefused() async throws {
        let folder = try TemporaryFolder()
        let queue = try DatabaseQueue(path: folder.notesFile.path)
        try await queue.write { db in
            try db.execute(sql: "CREATE TABLE notes (id TEXT PRIMARY KEY NOT NULL, body TEXT NOT NULL)")
            try db.execute(sql: "PRAGMA user_version = 1")
        }
        try queue.close()

        await #expect(throws: NotesRepositoryError.damagedSchema) { try await repository(folder).open() }
    }

    @Test(.timeLimit(.minutes(1))) func bytesThatArentSQLiteFailToOpenAndAreLeftAlone() async throws {
        let folder = try TemporaryFolder()
        let garbage = Data(String(repeating: "not a database ", count: 100).utf8)
        try garbage.write(to: folder.notesFile)

        await #expect(throws: (any Error).self) { try await repository(folder).open() }

        #expect(try Data(contentsOf: folder.notesFile) == garbage)
    }

    /// A crash right after SQLite made the file, before the schema went in, leaves an empty file; it is initialized.
    @Test(.timeLimit(.minutes(1))) func anEmptyFileIsInitialized() async throws {
        let folder = try TemporaryFolder()
        try Data().write(to: folder.notesFile)
        let repository = repository(folder)

        try await repository.open()
        _ = try await repository.create(body: "works")
        await repository.close()

        #expect(try userVersion(folder.notesFile) == 1)
    }

    // MARK: Notes

    @Test(.timeLimit(.minutes(1))) func createGetUpdateDeleteAndReopen() async throws {
        let folder = try TemporaryFolder()
        let clock = Clock()
        let repository = repository(folder, clock: clock)
        try await repository.open()

        let created = try await repository.create(body: "Groceries\nmilk")
        #expect(ULID.isCanonical(created.id))
        #expect(created.createdAtMilliseconds == 1_000 && created.updatedAtMilliseconds == 1_000)
        #expect(try await repository.note(id: created.id) == created)

        clock.advance(by: 5)
        let updated = try await repository.updateBody(id: created.id, to: "Groceries\nmilk\neggs")
        #expect(updated.body == "Groceries\nmilk\neggs")
        #expect(updated.createdAtMilliseconds == 1_000)
        #expect(updated.updatedAtMilliseconds == 1_005)
        await repository.close()

        let reopened = self.repository(folder)
        try await reopened.open()
        #expect(try await reopened.note(id: created.id) == updated, "Saved to the file")
        try await reopened.delete(id: created.id)
        #expect(try await reopened.note(id: created.id) == nil)
        try await reopened.delete(id: created.id) // already gone: fine
        await #expect(throws: NotesRepositoryError.notFound) { try await reopened.updateBody(id: created.id, to: "back?") }
        #expect(try await reopened.list(sortedBy: .updated).isEmpty, "A failed update creates nothing")
        await reopened.close()
    }

    @Test(.timeLimit(.minutes(1))) func listsByLastChangeOrByTitle() async throws {
        let folder = try TemporaryFolder()
        let clock = Clock()
        let repository = repository(folder, clock: clock)
        try await repository.open()
        let ten = try await repository.create(body: "note 10")
        clock.advance()
        let two = try await repository.create(body: "Note 2")
        clock.advance()
        let apple = try await repository.create(body: "\n  apple pie\nrecipe")
        clock.advance()
        _ = try await repository.updateBody(id: ten.id, to: "note 10 edited")

        #expect(try await repository.list(sortedBy: .updated).map(\.id) == [ten.id, apple.id, two.id])
        // Numbers by value and case ignored, as Finder sorts; the title skips blank lines and trims.
        #expect(try await repository.list(sortedBy: .title).map(\.title) == ["apple pie", "Note 2", "note 10 edited"])
        await repository.close()
    }

    /// Two notes changed in the same millisecond: the newer ID (created later) comes first, in both orders.
    @Test(.timeLimit(.minutes(1))) func tiesFallBackToTheNewerNote() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        try await repository.open()
        let first = try await repository.create(body: "Same")
        try await Task.sleep(for: .milliseconds(2)) // a later ULID time
        let second = try await repository.create(body: "Same")

        #expect(try await repository.list(sortedBy: .updated).map(\.id) == [second.id, first.id])
        #expect(try await repository.list(sortedBy: .title).map(\.id) == [second.id, first.id])
        await repository.close()
    }

    @Test(.timeLimit(.minutes(1))) func searchMatchesAnyPartOfTheBodyIgnoringASCIICase() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        try await repository.open()
        let shopping = try await repository.create(body: "Shopping\nBuy MILK today")
        _ = try await repository.create(body: "Ideas")

        #expect(try await repository.search("milk", sortedBy: .updated).map(\.id) == [shopping.id])
        #expect(try await repository.search("shop", sortedBy: .title).map(\.id) == [shopping.id])
        #expect(try await repository.search("absent", sortedBy: .updated).isEmpty)
        #expect(try await repository.search("   ", sortedBy: .updated).count == 2, "Blank lists everything")
        await repository.close()
    }

    /// `%`, `_` and `\` are wildcards or the escape in `LIKE`; typed into the search they must match only themselves.
    @Test(.timeLimit(.minutes(1))) func searchTreatsPercentUnderscoreAndBackslashLiterally() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        try await repository.open()
        let percent = try await repository.create(body: "100% sure")
        _ = try await repository.create(body: "1000 sure")
        let underscore = try await repository.create(body: "snake_case")
        _ = try await repository.create(body: "snakeXcase")
        let backslash = try await repository.create(body: #"C:\temp"#)
        _ = try await repository.create(body: "C:temp")

        #expect(try await repository.search("0%", sortedBy: .updated).map(\.id) == [percent.id])
        #expect(try await repository.search("%", sortedBy: .updated).map(\.id) == [percent.id])
        #expect(try await repository.search("e_c", sortedBy: .updated).map(\.id) == [underscore.id])
        #expect(try await repository.search("_", sortedBy: .updated).map(\.id) == [underscore.id])
        #expect(try await repository.search(#":\"#, sortedBy: .updated).map(\.id) == [backslash.id])
        #expect(try await repository.search(#"\t"#, sortedBy: .updated).map(\.id) == [backslash.id])
        await repository.close()
    }

    @Test func theLikePatternEscapesOnlyTheSpecialCharacters() {
        #expect(NotesSearch.likePattern(for: "plain") == "%plain%")
        #expect(NotesSearch.likePattern(for: #"50%_\x"#) == #"%50\%\_\\x%"#)
    }

    /// ISA-69 review: `"%\u{301}"` is one Swift `Character` that isn't `"%"`, but SQLite sees a bare `%` scalar. The
    /// escape works on scalars, so it is still escaped.
    @Test func theLikePatternEscapesASpecialScalarCarryingACombiningMark() {
        #expect(NotesSearch.likePattern(for: "%\u{301}").unicodeScalars.elementsEqual("%\\%\u{301}%".unicodeScalars))
        #expect(NotesSearch.likePattern(for: "_\u{301}").unicodeScalars.elementsEqual("%\\_\u{301}%".unicodeScalars))
        #expect(NotesSearch.likePattern(for: "\\\u{301}").unicodeScalars.elementsEqual("%\\\\\u{301}%".unicodeScalars))
    }

    @Test(.timeLimit(.minutes(1))) func aSpecialCharacterWithACombiningMarkMatchesOnlyItself() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        try await repository.open()
        let marked = try await repository.create(body: "a%\u{301}b")
        _ = try await repository.create(body: "aX\u{301}b")
        let underscored = try await repository.create(body: "c_\u{301}d")
        _ = try await repository.create(body: "cY\u{301}d")

        #expect(try await repository.search("%\u{301}", sortedBy: .updated).map(\.id) == [marked.id])
        #expect(try await repository.search("_\u{301}", sortedBy: .updated).map(\.id) == [underscored.id])
        await repository.close()
    }

    /// The fake folds case like SQLite's `LIKE`: A–Z only, so the screen-model tests can't pass on a match SQLite misses.
    @Test(.timeLimit(.minutes(1))) func theFakeAndSQLiteFoldCaseTheSameWay() async throws {
        let folder = try TemporaryFolder()
        let sqlite = repository(folder)
        let fake = InMemoryNotesRepository()
        try await sqlite.open()
        try await fake.open()
        let bodies = ["MILK", "Ärger", "ärger", "straße", "STRASSE"]
        for body in bodies {
            _ = try await sqlite.create(body: body)
            _ = try await fake.create(body: body)
        }
        for query in ["milk", "ärger", "ÄRGER", "strasse", "ß"] {
            let fromSQLite = try await sqlite.search(query, sortedBy: .title).map(\.body).sorted()
            let fromFake = try await fake.search(query, sortedBy: .title).map(\.body).sorted()
            #expect(fromSQLite == fromFake, "\(query)")
        }
        #expect(try await fake.search("ärger", sortedBy: .title).map(\.body) == ["ärger"], "Non-ASCII case is not folded")
        await sqlite.close()
    }

    @Test func theTitleIsTheFirstNonBlankLineTrimmed() {
        #expect(Note.title(of: "First\nSecond") == "First")
        #expect(Note.title(of: "\n \n\t  Indented title  \nmore") == "Indented title")
        #expect(Note.title(of: "") == Note.untitled)
        #expect(Note.title(of: " \n\n ") == Note.untitled)
        #expect(Note.title(of: "Windows\r\nline") == "Windows")
    }

    // MARK: Migration validation

    @Test(.timeLimit(.minutes(1))) func validationAcceptsAnEmptyFolderAndCurrentDataAndRejectsOtherVersions() async throws {
        let folder = try TemporaryFolder()
        try await NotesModule.storageMigration.validate(folder.url)
        #expect(!FileManager.default.fileExists(atPath: folder.notesFile.path), "Validation creates nothing")

        let repository = repository(folder)
        try await repository.open()
        _ = try await repository.create(body: "kept")
        await repository.close()
        try await NotesModule.storageMigration.validate(folder.url)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == [NotesSchema.fileName], "Validation adds no file beside the database")

        let other = try TemporaryFolder()
        try writeDatabase(other.notesFile, userVersion: 2)
        await #expect(throws: NotesRepositoryError.unsupportedSchema(found: 2)) { try await NotesModule.storageMigration.validate(other.url) }
    }

    /// Bumping `storageSchemaVersion` without writing the step must fail, never pass the data through unchanged.
    @Test(.timeLimit(.minutes(1))) func thereIsNoMigrationStepYet() async throws {
        let folder = try TemporaryFolder()
        await #expect(throws: NotesRepositoryError.noMigrationStep(from: 1)) { try await NotesModule.storageMigration.migrate(1, folder.url) }
    }
}
