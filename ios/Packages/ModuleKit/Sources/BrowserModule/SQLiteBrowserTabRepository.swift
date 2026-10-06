import Foundation
import GRDB
import ModuleKit

/// The tabs file's schema, one frozen copy per storage version, and the `PRAGMA user_version` check that guards it. See
/// "SQLite under the storage root" in AUTHORING.md: the version in the file equals the descriptor's
/// `storageSchemaVersion`, a new version is a storage migration step, and GRDB's `DatabaseMigrator` is never used.
enum BrowserSchema {
    /// Equal to `BrowserModule.descriptor.storageSchemaVersion`; a test pins the two together. B1 kept nothing under the
    /// storage root, so the tabs file starts at version 1 with no migration.
    static let version = 1
    static let fileName = "browser.sqlite"

    /// Version 1 (ISA-75). Never edit it once shipped: a later migration step starts from exactly this shape. The partial
    /// unique index keeps at most one selected tab in the file itself.
    enum V1 {
        static func create(_ db: Database) throws {
            try db.execute(sql: """
                CREATE TABLE tabs (
                    id TEXT PRIMARY KEY NOT NULL,
                    position INTEGER NOT NULL UNIQUE,
                    url TEXT,
                    title TEXT NOT NULL,
                    selected INTEGER NOT NULL
                );
                CREATE UNIQUE INDEX tabs_one_selected ON tabs(selected) WHERE selected = 1;
                PRAGMA user_version = 1;
                """)
        }
    }

    /// The columns of the current version, the ones the repository reads.
    static let columns = ["id", "position", "url", "title", "selected"]

    /// Version 0 and no tables: a file SQLite made before any schema went in. It holds no tabs.
    private static func isEmpty(_ db: Database) throws -> Bool {
        let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        let objects = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master") ?? 0
        return version == 0 && objects == 0
    }

    /// Opens `file` and proves it holds the current schema. A file that doesn't exist yet, or exists but is empty (no
    /// tables, version 0), gets the schema in one transaction, so a crash leaves either an empty file or a complete one.
    /// Anything else (another version, a version-0 file with tables, a missing table or column, bytes that aren't SQLite)
    /// throws and is left exactly as it was. Never migrates and never repairs by overwriting.
    static func open(_ file: URL) throws -> DatabaseQueue {
        let queue = try DatabaseQueue(path: file.path)
        do {
            let found = try queue.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0 }
            if found == 0, try queue.read(isEmpty) {
                // A second check inside the write, so nothing that appeared meanwhile is written over.
                try queue.write { db in
                    guard try isEmpty(db) else { throw BrowserTabRepositoryError.unsupportedSchema(found: 0) }
                    try V1.create(db)
                }
            } else if found != version {
                throw BrowserTabRepositoryError.unsupportedSchema(found: found)
            }
            do {
                try queue.read { db in _ = try Row.fetchAll(db, sql: "SELECT \(columns.joined(separator: ", ")) FROM tabs LIMIT 0") }
            } catch is DatabaseError {
                throw BrowserTabRepositoryError.damagedSchema
            }
            return queue
        } catch {
            try? queue.close()
            throw error
        }
    }
}

/// The SQLite adapter for `BrowserTabRepository`: one `browser.sqlite` under the module's storage root.
///
/// An actor whose methods call GRDB's blocking API, so every call runs to the end before the next starts, off the main
/// actor: a save in progress finishes before `close()`, and nothing reaches the file after it. A save is at most a few
/// dozen small rows, so holding a pool thread for it is fine.
actor SQLiteBrowserTabRepository: BrowserTabRepository {
    private enum State {
        case idle
        case open(DatabaseQueue)
        case closed
    }

    let file: URL
    private let closeDatabase: @Sendable (DatabaseQueue) throws -> Void
    private let reportCloseFailure: @Sendable (any Error) -> Void
    private let duringSave: @Sendable () -> Void
    private var state = State.idle

    /// Touches no files; `open()` does. `closeDatabase`, `reportCloseFailure` and `duringSave` (run inside a save's
    /// transaction, after its rows went in) are for tests; the module passes its logger, so a close that fails shows in
    /// the system log as `closeFailureMessage`.
    init(
        directory: URL,
        logger: ModuleLogger? = nil,
        closeDatabase: @escaping @Sendable (DatabaseQueue) throws -> Void = { try $0.close() },
        reportCloseFailure: (@Sendable (any Error) -> Void)? = nil,
        duringSave: @escaping @Sendable () -> Void = {}
    ) {
        file = directory.appendingPathComponent(BrowserSchema.fileName)
        self.closeDatabase = closeDatabase
        self.duringSave = duringSave
        self.reportCloseFailure = reportCloseFailure ?? { error in logger?.error(Self.closeFailureMessage(error)) }
    }

    /// The error's type name only: its description could hold a path or an address.
    static func closeFailureMessage(_ error: any Error) -> String {
        "Browser could not close its tabs file: \(type(of: error))"
    }

    func open() throws {
        switch state {
        case .open: return
        case .closed: throw BrowserTabRepositoryError.closed
        case .idle: state = .open(try BrowserSchema.open(file))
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
        case .idle: throw BrowserTabRepositoryError.notOpen
        case .closed: throw BrowserTabRepositoryError.closed
        case .open(let queue): return queue
        }
    }

    func load() throws -> SavedTabs {
        let rows = try database().read { db in
            try Row.fetchAll(db, sql: "SELECT id, url, title, selected FROM tabs ORDER BY position")
        }
        var saved = SavedTabs.empty
        for row in rows {
            // The file is input: IDs are normalized to the canonical uppercase here, per the repo's ULID rule.
            let id = (row["id"] as String).uppercased()
            let address: String? = row["url"]
            saved.tabs.append(SavedTab(id: id, url: address.flatMap(URL.init(string:)), title: row["title"]))
            if (row["selected"] as Int) == 1 { saved.selectedID = id }
        }
        return saved
    }

    /// Every row goes and the new list goes in, in one transaction, so a failure leaves the last saved list.
    func save(_ tabs: SavedTabs) throws {
        try database().write { db in
            try db.execute(sql: "DELETE FROM tabs")
            for (position, tab) in tabs.tabs.enumerated() {
                try db.execute(
                    sql: "INSERT INTO tabs (id, position, url, title, selected) VALUES (?, ?, ?, ?, ?)",
                    arguments: [tab.id, position, tab.url?.absoluteString, tab.title, tab.id == tabs.selectedID ? 1 : 0]
                )
            }
            duringSave()
        }
    }
}
