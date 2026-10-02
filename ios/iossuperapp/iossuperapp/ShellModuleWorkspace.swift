import Foundation
import GRDB
import ModuleKit
import ModuleHost

/// The unlocked workspace as the module host sees it: enabled state from `shell.sqlite`, and private module folders under the workspace.
/// Built only after `openWorkspace` succeeded, which validated the workspace and ran the shell migrations.
nonisolated struct ShellModuleWorkspace: ModuleWorkspace {
    let account: AccountContext
    private let workspaceDirectory: URL
    private let nowMilliseconds: @Sendable () -> Int64
    private let makeSessionID: @Sendable () throws -> String
    private let launchID: String
    /// Test seam: runs after Clear Data renamed the folder and before it touches the database.
    private let beforeClearingRows: @Sendable () throws -> Void
    /// The file operations Clear Data and its sweeps use; a test passes one that stops the app at any step (ISA-36).
    private let files: FileOps

    init(
        rootURL: URL,
        accountID: String,
        workspaceID: String,
        nowMilliseconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        makeSessionID: @escaping @Sendable () throws -> String = { try ULID.new() },
        launchID: String = AppLaunch.id,
        beforeClearingRows: @escaping @Sendable () throws -> Void = {},
        files: FileOps = .live
    ) {
        account = AccountContext(workosUserID: accountID, workspaceID: workspaceID)
        workspaceDirectory = WorkspaceLayout.directory(root: rootURL, workspaceID: workspaceID)
        self.nowMilliseconds = nowMilliseconds
        self.makeSessionID = makeSessionID
        self.launchID = launchID
        self.beforeClearingRows = beforeClearingRows
        self.files = files
    }

    var sessions: any ModuleSessionStore {
        let directory = workspaceDirectory
        let workspaceID = account.workspaceID
        return ShellModuleSessionStore(open: { try Self.openShellDatabase(directory: directory, workspaceID: workspaceID) }, nowMilliseconds: nowMilliseconds, makeSessionID: makeSessionID)
    }

    var notificationInbox: (any NotificationInbox)? {
        let directory = workspaceDirectory
        let workspaceID = account.workspaceID
        return ShellNotificationInbox(open: { try Self.openShellDatabase(directory: directory, workspaceID: workspaceID) }, nowMilliseconds: nowMilliseconds, makeID: makeSessionID)
    }

    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> {
        let saved = try await Self.openShellDatabase(directory: workspaceDirectory, workspaceID: account.workspaceID, readonly: true).read { db in
            try Dictionary(Row.fetchAll(db, sql: "SELECT module_id, enabled FROM module_state").map { (ModuleID($0["module_id"] as String), ($0["enabled"] as Int) == 1) }, uniquingKeysWith: { first, _ in first })
        }
        return Set(descriptors.filter { saved[$0.id] ?? $0.enabledByDefault }.map(\.id))
    }

    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL {
        try await prepareStorage(for: descriptor, migration: nil)
    }

    /// `@concurrent` for the same reason as `clearData`: finishing an interrupted clear writes the database synchronously.
    @concurrent func prepareStorage(for descriptor: ModuleDescriptor, migration: ModuleStorageMigration?) async throws -> URL {
        let migrator = try migrator(for: descriptor, migration: migration)
        try finishInterruptedClears(of: descriptor.id, in: workspaceDirectory.appendingPathComponent("modules", isDirectory: true))
        return try await migrator.prepare()
    }

    func storageConfirmed(for descriptor: ModuleDescriptor) async {
        // Best effort: an unconfirmed migration only keeps its old copy a little longer.
        try? migrator(for: descriptor, migration: nil).confirm()
    }

    func storageStarted(for descriptor: ModuleDescriptor) async {
        // Best effort: if removing the old copy fails, the next start finds both folders, paired by the journal, and tries again.
        try? migrator(for: descriptor, migration: nil).finishAfterStart()
    }

    /// Removes this module's data for this account only, in two named steps so a crash at any point is finished, never
    /// half-done. The folder is renamed to `.clearing-<ulid>-<module>`, which takes it out of use at once; then the module's
    /// settings and sessions go and its migration rows are closed; then it is renamed `.deleted-…` and removed. A failed
    /// database step moves the folder back, so the failure leaves the data in place; only if that move also fails does the
    /// next start finish the clear. A crash leaves `.clearing-…`, which the module's next storage preparation finishes
    /// before it can start, or `.deleted-…`, which any start sweeps. The database step also records a marker for the clear
    /// (ISA-60), so a `.clearing-…` folder whose rename keeps failing never has its rows cleared twice. `@concurrent`
    /// because it waits on disk and on other database writers, which must never happen on the main actor.
    @concurrent func clearData(for descriptor: ModuleDescriptor) async throws {
        guard descriptor.id.isValid, ULID.isCanonical(account.workspaceID) else { throw ModuleFailure(.storageUnavailable, message: "Invalid module or workspace ID") }
        let modules = workspaceDirectory.appendingPathComponent("modules", isDirectory: true)
        let folder = modules.appendingPathComponent(descriptor.id.rawValue, isDirectory: true)
        var clearing: (folder: URL, id: String)?
        if files.fileExists(atPath: folder.path) {
            let id = try ULID.new()
            let target = modules.appendingPathComponent("\(Self.clearingPrefix)\(id)-\(descriptor.id.rawValue)", isDirectory: true)
            try files.moveItem(at: folder, to: target)
            clearing = (target, id)
        }
        do {
            try beforeClearingRows()
            try Self.deleteShellRows(of: descriptor.id, marking: clearing.map { [$0.id] } ?? [], directory: workspaceDirectory, workspaceID: account.workspaceID, now: nowMilliseconds())
        } catch {
            // If even the move back fails, `.clearing-…` stays and the next start finishes the clear.
            if let clearing { try? files.moveItem(at: clearing.folder, to: folder) }
            throw error
        }
        if let clearing { discard(clearing.folder, in: modules) }
    }

    static let clearingPrefix = ".clearing-"
    static let deletedPrefix = ".deleted-"
    /// The `shell_settings` key of a clear's marker is this prefix and the ULID of its `.clearing-` folder; the value is
    /// the module ID. A marker means that clear's rows are gone; it lives only while the folder does.
    static let clearMarkerPrefix = "module_clear."

    /// Removes the module's settings and sessions, closes its migration rows, and records a marker for each clear in
    /// `clears`, all in one transaction, so a marker never exists without its rows gone, and a failure leaves neither.
    private static func deleteShellRows(of id: ModuleID, marking clears: [String], directory: URL, workspaceID: String, now: Int64) throws {
        try openShellDatabase(directory: directory, workspaceID: workspaceID).write { db in
            try db.execute(sql: "DELETE FROM module_settings WHERE module_id = ?", arguments: [id.rawValue])
            try db.execute(sql: "DELETE FROM module_sessions WHERE module_id = ?", arguments: [id.rawValue])
            try db.execute(sql: "UPDATE module_migrations SET state = 'failed', error_code = 'cleared' WHERE module_id = ?", arguments: [id.rawValue])
            for clear in clears {
                try db.execute(sql: """
                    INSERT INTO shell_settings (key, value, updated_at_ms) VALUES (?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at_ms = excluded.updated_at_ms
                    """, arguments: [clearMarkerPrefix + clear, id.rawValue, now])
            }
        }
    }

    /// The ULIDs of this module's clears whose rows are recorded as gone.
    private static func clearMarkers(of id: ModuleID, directory: URL, workspaceID: String) throws -> Set<String> {
        let keys = try openShellDatabase(directory: directory, workspaceID: workspaceID, readonly: true).read { db in
            try String.fetchAll(db, sql: "SELECT key FROM shell_settings WHERE key GLOB 'module_clear.*' AND value = ?", arguments: [id.rawValue])
        }
        return Set(keys.map { String($0.dropFirst(clearMarkerPrefix.count)) })
    }

    /// Removes markers whose folder is gone. Best effort: a leftover marker names a clear no folder carries any more, so it
    /// never decides anything, and the module's next storage preparation tries again.
    private func forgetMarkers(_ clears: Set<String>) {
        guard !clears.isEmpty else { return }
        do {
            try files.checkpoint("forgetClearMarkers")
            try Self.openShellDatabase(directory: workspaceDirectory, workspaceID: account.workspaceID).write { db in
                for clear in clears.sorted() { try db.execute(sql: "DELETE FROM shell_settings WHERE key = ?", arguments: [Self.clearMarkerPrefix + clear]) }
            }
        } catch {}
    }

    /// Marks a cleared folder as finished, then removes it and its marker. A leftover `.deleted-…` is swept by any later
    /// start, a leftover marker by the module's next storage preparation.
    private func discard(_ clearing: URL, in modules: URL) {
        let deleted = modules.appendingPathComponent(Self.deletedPrefix + clearing.lastPathComponent.dropFirst(Self.clearingPrefix.count), isDirectory: true)
        guard (try? files.moveItem(at: clearing, to: deleted)) != nil else { return }
        try? files.removeItem(at: deleted)
        if let clear = Self.clearID(named: clearing.lastPathComponent) { forgetMarkers([clear]) }
    }

    /// Finishes a clear of this module that a crash interrupted, before anything can start on its data. Only this module's
    /// `.clearing-…` folders are touched, from this module's own lane, so no running instance can have written since.
    ///
    /// A clear with a marker already removed its rows, so only its folder is left to discard (ISA-60). A `.clearing-…`
    /// folder stays for as long as its rename to `.deleted-…` fails, so this runs on every start until then, and by then
    /// the module may have saved settings, opened sessions and migrated its new data: clearing the rows again erased them,
    /// and erasing a later `switched` migration row left data-vK beside data-vN unexplained, so the module could not start.
    /// A clear without a marker never committed its rows, so they all go, whatever the clock said when they were written.
    /// A folder that can't be listed stops the start: taken as empty, it would hide an unfinished clear and make its marker
    /// look leaked, so the marker would go and a later start would clear the rows saved since the clear (ISA-60 review).
    private func finishInterruptedClears(of id: ModuleID, in modules: URL) throws {
        let names = try files.contentsOfDirectory(atPath: modules.path)
        let leftovers = names.filter { Self.clearedModule(named: $0) == id.rawValue }
        let clears = Set(leftovers.compactMap(Self.clearID(named:)))
        let marked: Set<String>
        do {
            marked = try Self.clearMarkers(of: id, directory: workspaceDirectory, workspaceID: account.workspaceID)
        } catch {
            // Only finishing a clear needs the markers; leftover markers alone can wait for a later start.
            if leftovers.isEmpty { return }
            throw error
        }
        // A kill between a discard and its marker's removal leaves the marker; it goes here so they never pile up.
        forgetMarkers(marked.subtracting(clears))
        guard !leftovers.isEmpty else { return }
        let unmarked = clears.subtracting(marked)
        if !unmarked.isEmpty {
            try files.checkpoint("finishInterruptedClears.deleteShellRows")
            try Self.deleteShellRows(of: id, marking: unmarked.sorted(), directory: workspaceDirectory, workspaceID: account.workspaceID, now: nowMilliseconds())
        }
        for name in leftovers { discard(modules.appendingPathComponent(name, isDirectory: true), in: modules) }
    }

    /// The module ID in a `.clearing-<ulid>-<module>` name.
    static func clearedModule(named name: String) -> String? {
        guard name.hasPrefix(clearingPrefix) else { return nil }
        let rest = name.dropFirst(clearingPrefix.count)
        guard rest.count > 27, ULID.isCanonical(String(rest.prefix(26))), rest.dropFirst(26).first == "-" else { return nil }
        return String(rest.dropFirst(27))
    }

    /// The ULID in a `.clearing-<ulid>-<module>` name, which names the clear and its marker.
    static func clearID(named name: String) -> String? {
        guard clearedModule(named: name) != nil else { return nil }
        return String(name.dropFirst(clearingPrefix.count).prefix(26))
    }

    /// Removes folders whose clear already finished. They are never data anything uses.
    private static func sweepDeleted(in modules: URL, files: FileOps) {
        for name in (try? files.contentsOfDirectory(atPath: modules.path)) ?? [] where name.hasPrefix(deletedPrefix) {
            try? files.removeItem(at: modules.appendingPathComponent(name))
        }
    }

    /// The module's folder and migration journal for this account. Modules data lives under `modules/<id>/` only.
    func migrator(for descriptor: ModuleDescriptor, migration: ModuleStorageMigration?, fault: @escaping @Sendable (ModuleDataMigrator.Step) throws -> Void = { _ in }) throws -> ModuleDataMigrator {
        guard descriptor.id.isValid, ULID.isCanonical(account.workspaceID) else { throw ModuleFailure(.storageUnavailable, message: "Invalid module or workspace ID") }
        let modules = workspaceDirectory.appendingPathComponent("modules", isDirectory: true)
        try files.createDirectory(at: modules, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        Self.sweepDeleted(in: modules, files: files)
        let directory = workspaceDirectory
        let workspaceID = account.workspaceID
        var migrator = ModuleDataMigrator(
            moduleFolder: modules.appendingPathComponent(descriptor.id.rawValue, isDirectory: true),
            moduleID: descriptor.id,
            currentVersion: descriptor.storageSchemaVersion,
            migration: migration,
            journal: ShellModuleMigrationJournal(open: { try Self.openShellDatabase(directory: directory, workspaceID: workspaceID) }, nowMilliseconds: nowMilliseconds, files: files),
            makeID: { try ULID.new() },
            launchID: launchID,
            files: files
        )
        migrator.fault = fault
        return migrator
    }

    func setEnabled(_ enabled: Bool, for id: ModuleID) async throws {
        let now = nowMilliseconds()
        try await Self.openShellDatabase(directory: workspaceDirectory, workspaceID: account.workspaceID).write { db in
            try db.execute(sql: """
                INSERT INTO module_state (module_id, enabled, updated_at_ms) VALUES (?, ?, ?)
                ON CONFLICT(module_id) DO UPDATE SET enabled = excluded.enabled, updated_at_ms = excluded.updated_at_ms
                """, arguments: [id.rawValue, enabled ? 1 : 0, now])
        }
    }

    func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage {
        let directory = workspaceDirectory
        let workspaceID = account.workspaceID
        return ShellModuleSettingsStorage(moduleID: descriptor.id, open: { try Self.openShellDatabase(directory: directory, workspaceID: workspaceID) }, nowMilliseconds: nowMilliseconds)
    }

    /// Opens the existing shell database. GRDB would create a missing file, hiding a damaged workspace behind an empty one.
    private static func openShellDatabase(directory: URL, workspaceID: String, readonly: Bool = false) throws -> DatabaseQueue {
        let database = directory.appendingPathComponent(WorkspaceLayout.shellDatabaseName)
        guard ULID.isCanonical(workspaceID), FileManager.default.fileExists(atPath: database.path) else { throw LocalSetupError.damagedWorkspace }
        var configuration = Configuration()
        configuration.readonly = readonly
        // Each call opens its own connection, so two writers at once (a settings save beside a session update) would
        // otherwise fail at once with SQLITE_BUSY instead of waiting their turn.
        configuration.busyMode = .timeout(5)
        return try DatabaseQueue(path: database.path, configuration: configuration)
    }
}

/// What Diagnostics reads about this account: sizes, the shell's migrations, and the module migration journal. Read-only.
extension ShellModuleWorkspace: WorkspaceDiagnostics {
    /// Bytes under the module's own folder in this account; nil when it has none yet. Content is never read. `@concurrent`
    /// because walking a large folder must not stall the screen that asked.
    @concurrent func storageBytes(for id: ModuleID) async -> Int64? {
        guard id.isValid else { return nil }
        let folder = workspaceDirectory.appendingPathComponent("modules", isDirectory: true).appendingPathComponent(id.rawValue, isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return Self.bytes(under: folder)
    }

    func shellMigrations() async throws -> [String] {
        try await Self.openShellDatabase(directory: workspaceDirectory, workspaceID: account.workspaceID, readonly: true).read { db in
            // In the order they were applied: sorting the names as text would put v10 before v2.
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid").map(Self.safeCode)
        }
    }

    func shellDatabaseBytes() -> Int64 {
        let database = workspaceDirectory.appendingPathComponent(WorkspaceLayout.shellDatabaseName)
        return ["", "-wal"].reduce(0) { total, suffix in total + Self.fileBytes(URL(fileURLWithPath: database.path + suffix)) }
    }

    func backupMarker() -> String {
        switch ShellDatabaseBackup(databaseURL: workspaceDirectory.appendingPathComponent(WorkspaceLayout.shellDatabaseName)).readMarker() {
        case .absent: "none"
        case .unresolved: "migrating"
        case .finished: "migrated"
        case .unreadable: "unreadable"
        }
    }

    func moduleMigrations(limit: Int) async throws -> [DiagnosticReport.Migration] {
        try await Self.openShellDatabase(directory: workspaceDirectory, workspaceID: account.workspaceID, readonly: true).read { db in
            // Diagnostics exists for damaged data, so a malformed row is skipped rather than trapping, and the text columns
            // go through `safeCode` because they are free TEXT that a future writer could fill with anything.
            // Read through DatabaseValue: GRDB's typed subscript traps on a value it can't convert, even as an optional.
            try Row.fetchAll(db, sql: "SELECT module_id, from_schema, to_schema, state, error_code, started_at_ms FROM module_migrations ORDER BY started_at_ms DESC, rowid DESC LIMIT ?", arguments: [limit]).compactMap { row in
                func value<T: DatabaseValueConvertible>(_ column: String) -> T? { T.fromDatabaseValue(row[column] as DatabaseValue) }
                guard let moduleID: String = value("module_id"), let from: Int = value("from_schema"), let to: Int = value("to_schema"),
                      let state: String = value("state"), let started: Int64 = value("started_at_ms") else { return nil }
                return DiagnosticReport.Migration(moduleID: Self.safeCode(moduleID), fromSchema: from, toSchema: to, state: Self.safeCode(state), errorCode: (value("error_code") as String?).map(Self.safeCode), startedAtMilliseconds: started)
            }
        }
    }

    /// A stored code as it may appear in a report: up to 64 of `a-z A-Z 0-9 . _ -`, otherwise "invalid".
    static func safeCode(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !value.isEmpty, value.count <= 64, value.unicodeScalars.allSatisfy(allowed.contains) else { return "invalid" }
        return value
    }

    private static func bytes(under folder: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    private static func fileBytes(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }
}

/// One module's row in `module_settings` for the open workspace.
nonisolated struct ShellModuleSettingsStorage: ModuleSettingsStorage {
    let moduleID: ModuleID
    let open: @Sendable () throws -> DatabaseQueue
    let nowMilliseconds: @Sendable () -> Int64

    func load() async throws -> StoredModuleSettings? {
        try await open().read { db in
            try Row.fetchOne(db, sql: "SELECT schema_version, payload_json FROM module_settings WHERE module_id = ?", arguments: [moduleID.rawValue]).map {
                StoredModuleSettings(schemaVersion: $0["schema_version"], payload: Data(($0["payload_json"] as String).utf8))
            }
        }
    }

    func save(_ settings: StoredModuleSettings) async throws {
        guard let json = String(data: settings.payload, encoding: .utf8) else { throw ModuleSettingsError.unreadable }
        let now = nowMilliseconds()
        try await open().write { db in
            try db.execute(sql: """
                INSERT INTO module_settings (module_id, schema_version, payload_json, updated_at_ms) VALUES (?, ?, ?, ?)
                ON CONFLICT(module_id) DO UPDATE SET schema_version = excluded.schema_version, payload_json = excluded.payload_json, updated_at_ms = excluded.updated_at_ms
                """, arguments: [moduleID.rawValue, settings.schemaVersion, json, now])
        }
    }

    /// One UPDATE whose WHERE matches the expected row, so SQLite checks and writes atomically even against another
    /// connection's save. `load` reads `payload_json` as UTF-8 text, so comparing the same text matches exactly what it read.
    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool {
        guard let json = String(data: settings.payload, encoding: .utf8) else { throw ModuleSettingsError.unreadable }
        guard let expectedJSON = String(data: expected.payload, encoding: .utf8) else { return false }
        let now = nowMilliseconds()
        return try await open().write { db in
            try db.execute(sql: """
                UPDATE module_settings SET schema_version = ?, payload_json = ?, updated_at_ms = ?
                WHERE module_id = ? AND schema_version = ? AND payload_json = ?
                """, arguments: [settings.schemaVersion, json, now, moduleID.rawValue, expected.schemaVersion, expectedJSON])
            return db.changesCount == 1
        }
    }
}

/// The account's `notifications` table. Rows are only added and marked read or unread; V1 never deletes them.
nonisolated struct ShellNotificationInbox: NotificationInbox {
    let open: @Sendable () throws -> DatabaseQueue
    let nowMilliseconds: @Sendable () -> Int64
    let makeID: @Sendable () throws -> String

    func add(_ notification: ModuleNotification, from moduleID: ModuleID) async throws -> NotificationRecord {
        try notification.validate()
        let record = NotificationRecord(id: try makeID(), moduleID: moduleID, title: notification.title, body: notification.body, destination: notification.destination, createdAtMilliseconds: nowMilliseconds(), readAtMilliseconds: nil)
        try await open().write { db in
            try db.execute(sql: "INSERT INTO notifications (notification_id, module_id, title, body, destination, created_at_ms) VALUES (?, ?, ?, ?, ?, ?)", arguments: [record.id, moduleID.rawValue, record.title, record.body, record.destination, record.createdAtMilliseconds])
        }
        return record
    }

    /// One read transaction, so the list and the count always agree.
    func snapshot(limit: Int) async throws -> NotificationSnapshot {
        try await open().read { db in
            let entries = try Row.fetchAll(db, sql: "SELECT * FROM notifications ORDER BY created_at_ms DESC, rowid DESC LIMIT ?", arguments: [limit]).map(Self.record)
            let unread = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM notifications WHERE read_at_ms IS NULL") ?? 0
            return NotificationSnapshot(entries: entries, unreadCount: unread)
        }
    }

    func entry(id: String) async throws -> NotificationRecord? {
        try await open().read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM notifications WHERE notification_id = ?", arguments: [id]).map(Self.record)
        }
    }

    private static func record(_ row: Row) -> NotificationRecord {
        NotificationRecord(id: row["notification_id"], moduleID: ModuleID(row["module_id"] as String), title: row["title"], body: row["body"], destination: row["destination"], createdAtMilliseconds: row["created_at_ms"], readAtMilliseconds: row["read_at_ms"])
    }

    func setRead(_ read: Bool, id: String) async throws {
        let now = nowMilliseconds()
        try await open().write { db in
            if read {
                // Keeps the first read time when marked read twice.
                try db.execute(sql: "UPDATE notifications SET read_at_ms = ? WHERE notification_id = ? AND read_at_ms IS NULL", arguments: [now, id])
            } else {
                try db.execute(sql: "UPDATE notifications SET read_at_ms = NULL WHERE notification_id = ?", arguments: [id])
            }
        }
    }
}

/// The account's `module_sessions` table. Closing marks a session closed rather than deleting it.
nonisolated struct ShellModuleSessionStore: ModuleSessionStore {
    let open: @Sendable () throws -> DatabaseQueue
    let nowMilliseconds: @Sendable () -> Int64
    let makeSessionID: @Sendable () throws -> String

    func openSessions() async throws -> [ModuleSessionRecord] {
        try await open().read { db in
            try Row.fetchAll(db, sql: "SELECT session_id, module_id, activity_title, last_active_at_ms FROM module_sessions WHERE state = 'open'").map(Self.record)
        }
    }

    func openOrReuse(for moduleID: ModuleID) async throws -> ModuleSessionRecord {
        let now = nowMilliseconds()
        let makeSessionID = makeSessionID
        return try await open().write { db in
            if let row = try Row.fetchOne(db, sql: "SELECT session_id, module_id, activity_title, last_active_at_ms FROM module_sessions WHERE module_id = ? AND state = 'open'", arguments: [moduleID.rawValue]) {
                var existing = Self.record(row)
                try db.execute(sql: "UPDATE module_sessions SET last_active_at_ms = ? WHERE session_id = ?", arguments: [now, existing.id])
                existing.lastActiveAtMilliseconds = now
                return existing
            }
            // Only a new session needs an ID, so reusing one never depends on the ID generator.
            let newID = try makeSessionID()
            try db.execute(sql: "INSERT INTO module_sessions (session_id, module_id, created_at_ms, last_active_at_ms, state) VALUES (?, ?, ?, ?, 'open')", arguments: [newID, moduleID.rawValue, now, now])
            return ModuleSessionRecord(id: newID, moduleID: moduleID, activityTitle: nil, lastActiveAtMilliseconds: now)
        }
    }

    func close(_ sessionID: String) async throws {
        try await open().write { db in
            try db.execute(sql: "UPDATE module_sessions SET state = 'closed' WHERE session_id = ?", arguments: [sessionID])
        }
    }

    func setActivityTitle(_ title: String?, for sessionID: String) async throws {
        try await open().write { db in
            try db.execute(sql: "UPDATE module_sessions SET activity_title = ? WHERE session_id = ? AND state = 'open'", arguments: [title, sessionID])
        }
    }

    private static func record(_ row: Row) -> ModuleSessionRecord {
        ModuleSessionRecord(id: row["session_id"], moduleID: ModuleID(row["module_id"] as String), activityTitle: row["activity_title"], lastActiveAtMilliseconds: row["last_active_at_ms"])
    }
}
