import Foundation
import GRDB
import ModuleKit

/// The notes file's schema, one frozen copy per storage version, and the `PRAGMA user_version` check that guards it. See
/// "SQLite under the storage root" in AUTHORING.md: the version in the file must equal the descriptor's
/// `storageSchemaVersion`, a new version is a storage migration step, and GRDB's `DatabaseMigrator` is never used.
enum NotesSchema {
    /// Equal to `NotesModule.descriptor.storageSchemaVersion`; a test pins the two together.
    static let version = 1
    static let fileName = "notes.sqlite"

    /// Version 1. Never edit it once shipped: a later migration step starts from exactly this shape.
    enum V1 {
        static func create(_ db: Database) throws {
            try db.execute(sql: """
                CREATE TABLE notes (
                    id TEXT PRIMARY KEY NOT NULL,
                    body TEXT NOT NULL,
                    created_at_ms INTEGER NOT NULL,
                    updated_at_ms INTEGER NOT NULL
                );
                CREATE INDEX notes_updated_at ON notes(updated_at_ms);
                PRAGMA user_version = 1;
                """)
        }
    }

    /// Opens `file` and proves it holds the current schema. A file that doesn't exist yet, or exists but is empty (no
    /// tables, version 0), gets the current schema when `createIfNew` is set, in one transaction, so a crash leaves either
    /// an empty file or a complete one. Anything else (another version, a version-0 file with tables, bytes that aren't
    /// SQLite) throws and is left exactly as it was, for a later build or fix to read. Never repairs by overwriting.
    static func open(_ file: URL, createIfNew: Bool) throws -> DatabaseQueue {
        let queue = try DatabaseQueue(path: file.path)
        do {
            let found = try queue.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0 }
            if found == 0, createIfNew, try queue.read({ db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master") ?? 0 }) == 0 {
                // A second check inside the write, so nothing that appeared meanwhile is written over.
                try queue.write { db in
                    guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master") == 0 else { throw NotesRepositoryError.unsupportedSchema(found: 0) }
                    try V1.create(db)
                }
            } else if found != version {
                throw NotesRepositoryError.unsupportedSchema(found: found)
            }
            try checkTable(queue)
            return queue
        } catch {
            try? queue.close()
            throw error
        }
    }

    /// The right version isn't enough: the table and its columns must read too. One check for `open` and `validate`.
    private static func checkTable(_ queue: DatabaseQueue) throws {
        do {
            try queue.read { db in _ = try Row.fetchAll(db, sql: "SELECT id, body, created_at_ms, updated_at_ms FROM notes LIMIT 0") }
        } catch is DatabaseError {
            throw NotesRepositoryError.damagedSchema
        }
    }

    /// The storage migration's validation: opens the copy (which checks the version and the table, as `start()` does),
    /// and closes it before returning, so the shell can rename the folder. A folder with no file yet (no note ever saved)
    /// is valid.
    static func validate(directory: URL) throws {
        let file = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try open(file, createIfNew: false).close()
    }
}

/// The SQLite adapter for `NotesRepository`: one `notes.sqlite` under the module's storage root.
///
/// An actor whose methods call GRDB's blocking API, so every call runs to the end before the next starts: a write in
/// progress finishes before `close()`, and nothing reaches the file after it. Each call is a small statement on a small
/// file, so holding a pool thread for it is fine.
actor SQLiteNotesRepository: NotesRepository {
    private enum State {
        case idle
        case open(DatabaseQueue)
        case closed
    }

    let file: URL
    private let now: @Sendable () -> Int64
    private let closeDatabase: @Sendable (DatabaseQueue) throws -> Void
    private let reportCloseFailure: @Sendable (any Error) -> Void
    private var state = State.idle

    /// Touches no files; `open()` does. `now`, `closeDatabase` and `reportCloseFailure` are for tests; the module passes
    /// its logger, so a close that fails shows in the system log as `closeFailureMessage`.
    init(
        directory: URL,
        logger: ModuleLogger? = nil,
        now: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) },
        closeDatabase: @escaping @Sendable (DatabaseQueue) throws -> Void = { try $0.close() },
        reportCloseFailure: (@Sendable (any Error) -> Void)? = nil
    ) {
        file = directory.appendingPathComponent(NotesSchema.fileName)
        self.now = now
        self.closeDatabase = closeDatabase
        self.reportCloseFailure = reportCloseFailure ?? { error in logger?.error(Self.closeFailureMessage(error)) }
    }

    /// The error's type name only: its description could hold a path or note text.
    static func closeFailureMessage(_ error: any Error) -> String {
        "Notes could not close its database: \(type(of: error))"
    }

    func open() throws {
        switch state {
        case .open: return
        case .closed: throw NotesRepositoryError.closed
        case .idle: state = .open(try NotesSchema.open(file, createIfNew: true))
        }
    }

    /// A close that fails is reported, not thrown (`stop()` can't throw); GRDB then closes the connection when the queue
    /// is released. Later calls throw `closed` either way.
    func close() {
        if case .open(let queue) = state {
            do { try closeDatabase(queue) } catch { reportCloseFailure(error) }
        }
        state = .closed
    }

    private func database() throws -> DatabaseQueue {
        switch state {
        case .idle: throw NotesRepositoryError.notOpen
        case .closed: throw NotesRepositoryError.closed
        case .open(let queue): return queue
        }
    }

    private static let columns = "id, body, created_at_ms, updated_at_ms"

    private static func note(_ row: Row) -> Note {
        Note(id: row["id"], body: row["body"], createdAtMilliseconds: row["created_at_ms"], updatedAtMilliseconds: row["updated_at_ms"])
    }

    func list(sortedBy sort: NoteSort) throws -> [Note] {
        let rows = try database().read { db in
            try Row.fetchAll(db, sql: "SELECT \(Self.columns) FROM notes ORDER BY updated_at_ms DESC, id DESC")
        }
        return ordered(rows.map(Self.note), by: sort)
    }

    func search(_ text: String, sortedBy sort: NoteSort) throws -> [Note] {
        guard !NotesSearch.isBlankQuery(text) else { return try list(sortedBy: sort) }
        let rows = try database().read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT \(Self.columns) FROM notes WHERE body LIKE ? ESCAPE '\\' ORDER BY updated_at_ms DESC, id DESC",
                arguments: [NotesSearch.likePattern(for: text)]
            )
        }
        return ordered(rows.map(Self.note), by: sort)
    }

    /// SQL already returns last-changed-first; only the title order is done here, since the title isn't stored.
    private func ordered(_ notes: [Note], by sort: NoteSort) -> [Note] {
        sort == .updated ? notes : sort.apply(notes)
    }

    func note(id: String) throws -> Note? {
        try database().read { db in
            try Row.fetchOne(db, sql: "SELECT \(Self.columns) FROM notes WHERE id = ?", arguments: [id]).map(Self.note)
        }
    }

    func create(body: String) throws -> Note {
        let queue = try database()
        let stamp = now()
        let note = Note(id: try ULID.new(), body: body, createdAtMilliseconds: stamp, updatedAtMilliseconds: stamp)
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO notes (id, body, created_at_ms, updated_at_ms) VALUES (?, ?, ?, ?)",
                arguments: [note.id, note.body, note.createdAtMilliseconds, note.updatedAtMilliseconds]
            )
        }
        return note
    }

    func updateBody(id: String, to body: String) throws -> Note {
        let stamp = now()
        return try database().write { db in
            try db.execute(sql: "UPDATE notes SET body = ?, updated_at_ms = ? WHERE id = ?", arguments: [body, stamp, id])
            guard db.changesCount == 1, let row = try Row.fetchOne(db, sql: "SELECT \(Self.columns) FROM notes WHERE id = ?", arguments: [id]) else {
                throw NotesRepositoryError.notFound
            }
            return Self.note(row)
        }
    }

    func delete(id: String) throws {
        try database().write { db in try db.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [id]) }
    }
}
