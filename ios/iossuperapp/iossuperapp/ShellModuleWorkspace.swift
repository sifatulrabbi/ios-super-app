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

    init(rootURL: URL, accountID: String, workspaceID: String, nowMilliseconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }) {
        account = AccountContext(workosUserID: accountID, workspaceID: workspaceID)
        workspaceDirectory = WorkspaceLayout.directory(root: rootURL, workspaceID: workspaceID)
        self.nowMilliseconds = nowMilliseconds
    }

    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> {
        let saved = try await Self.openShellDatabase(directory: workspaceDirectory, workspaceID: account.workspaceID, readonly: true).read { db in
            try Dictionary(Row.fetchAll(db, sql: "SELECT module_id, enabled FROM module_state").map { (ModuleID($0["module_id"] as String), ($0["enabled"] as Int) == 1) }, uniquingKeysWith: { first, _ in first })
        }
        return Set(descriptors.filter { saved[$0.id] ?? $0.enabledByDefault }.map(\.id))
    }

    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL {
        guard descriptor.id.isValid, ULID.isCanonical(account.workspaceID) else { throw ModuleFailure(.storageUnavailable, message: "Invalid module or workspace ID") }
        let files = FileManager.default
        let moduleFolder = workspaceDirectory.appendingPathComponent("modules", isDirectory: true).appendingPathComponent(descriptor.id.rawValue, isDirectory: true)
        let current = "data-v\(descriptor.storageSchemaVersion)"
        let root = moduleFolder.appendingPathComponent(current, isDirectory: true)
        if files.fileExists(atPath: moduleFolder.path) {
            // Data in another schema folder needs a migration (ISA-8). Never start the module beside it, even when the current folder exists too.
            // Compare names exactly, so a zero-padded `data-v01` counts as another folder rather than as `data-v1`.
            let others = try files.contentsOfDirectory(atPath: moduleFolder.path)
                .filter { $0.wholeMatch(of: /data-v[0-9]+/) != nil && $0 != current }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            if let other = others.first {
                throw ModuleFailure(.storageUnavailable, message: "Found \(other); this build reads \(current)")
            }
        }
        for folder in [moduleFolder.deletingLastPathComponent(), moduleFolder, root] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        }
        return root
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
