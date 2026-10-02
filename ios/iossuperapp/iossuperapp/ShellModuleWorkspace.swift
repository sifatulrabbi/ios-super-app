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

    init(
        rootURL: URL,
        accountID: String,
        workspaceID: String,
        nowMilliseconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        makeSessionID: @escaping @Sendable () throws -> String = { try ULID.new() },
        launchID: String = AppLaunch.id
    ) {
        account = AccountContext(workosUserID: accountID, workspaceID: workspaceID)
        workspaceDirectory = WorkspaceLayout.directory(root: rootURL, workspaceID: workspaceID)
        self.nowMilliseconds = nowMilliseconds
        self.makeSessionID = makeSessionID
        self.launchID = launchID
    }

    var sessions: any ModuleSessionStore {
        let directory = workspaceDirectory
        let workspaceID = account.workspaceID
        return ShellModuleSessionStore(open: { try Self.openShellDatabase(directory: directory, workspaceID: workspaceID) }, nowMilliseconds: nowMilliseconds, makeSessionID: makeSessionID)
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

    func prepareStorage(for descriptor: ModuleDescriptor, migration: ModuleStorageMigration?) async throws -> URL {
        try await migrator(for: descriptor, migration: migration).prepare()
    }

    func storageConfirmed(for descriptor: ModuleDescriptor) async {
        // Best effort: an unconfirmed migration only keeps its old copy a little longer.
        try? migrator(for: descriptor, migration: nil).confirm()
    }

    func storageStarted(for descriptor: ModuleDescriptor) async {
        // Best effort: if removing the old copy fails, the next start finds both folders, paired by the journal, and tries again.
        try? migrator(for: descriptor, migration: nil).finishAfterStart()
    }

    /// The module's folder and migration journal for this account. Modules data lives under `modules/<id>/` only.
    func migrator(for descriptor: ModuleDescriptor, migration: ModuleStorageMigration?, fault: @escaping @Sendable (ModuleDataMigrator.Step) throws -> Void = { _ in }) throws -> ModuleDataMigrator {
        guard descriptor.id.isValid, ULID.isCanonical(account.workspaceID) else { throw ModuleFailure(.storageUnavailable, message: "Invalid module or workspace ID") }
        let files = FileManager.default
        let modules = workspaceDirectory.appendingPathComponent("modules", isDirectory: true)
        try files.createDirectory(at: modules, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        let directory = workspaceDirectory
        let workspaceID = account.workspaceID
        var migrator = ModuleDataMigrator(
            moduleFolder: modules.appendingPathComponent(descriptor.id.rawValue, isDirectory: true),
            moduleID: descriptor.id,
            currentVersion: descriptor.storageSchemaVersion,
            migration: migration,
            journal: ShellModuleMigrationJournal(open: { try Self.openShellDatabase(directory: directory, workspaceID: workspaceID) }, nowMilliseconds: nowMilliseconds),
            makeID: { try ULID.new() },
            launchID: launchID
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
        return try DatabaseQueue(path: database.path, configuration: configuration)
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
