import Foundation
import SQLite3
import Testing
@testable import iossuperapp

/// Opening an existing workspace now migrates `shell.sqlite`. Before ISA-17 the migrator ran only when a workspace was created.
struct ShellWorkspaceMigrationTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private func readyWorkspace() async throws -> (LocalAccountSetupService, URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa17-\(UUID().uuidString)", isDirectory: true)
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { Self.workspaceID }, nowMilliseconds: { 1_800_000_000_000 })
        _ = try await service.prepare(accountID: "user_server")
        try await service.createPIN(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
        return (service, root, root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"))
    }

    @Test func aWorkspaceCreatedBeforeModulesGainsTheModuleTablesOnOpenWithItsRowsUntouched() async throws {
        let (service, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        // Put the database back to exactly what an ISA-15/16 build left: workspace-v1 only.
        try SQL.exec(database, """
            DROP TABLE module_state;
            DROP TABLE module_settings;
            DROP TABLE module_sessions;
            DROP TABLE module_migrations;
            DROP TABLE notifications;
            DROP TABLE shell_settings;
            DELETE FROM grdb_migrations WHERE identifier IN ('workspace-v2-modules', 'workspace-v3-sessions', 'workspace-v4-module-migrations', 'workspace-v5-notifications', 'workspace-v6-shell-settings');
            """)
        #expect(try SQL.tables(database) == ["workspace_metadata"])

        try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(try SQL.tables(database).isSuperset(of: ["workspace_metadata", "module_state", "module_settings", "module_sessions", "module_migrations", "notifications"]))
        #expect(try SQL.strings(database, "SELECT workspace_id || ':' || workos_user_id || ':' || created_at_ms FROM workspace_metadata") == ["\(Self.workspaceID):user_server:1800000000000"])
        #expect(try SQL.strings(database, "SELECT identifier FROM grdb_migrations ORDER BY identifier") == ["workspace-v1", "workspace-v2-modules", "workspace-v3-sessions", "workspace-v4-module-migrations", "workspace-v5-notifications", "workspace-v6-shell-settings"])
    }

    @Test func aWorkspaceFromTheMigrationsBuildGainsTheNotificationsTableWithItsRowsUntouched() async throws {
        let (service, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        // What an ISA-22/23 build left: v1 to v4, with settings and a journal row.
        try SQL.exec(database, """
            DROP TABLE notifications;
            DROP TABLE shell_settings;
            DELETE FROM grdb_migrations WHERE identifier IN ('workspace-v5-notifications', 'workspace-v6-shell-settings');
            INSERT INTO module_settings (module_id, schema_version, payload_json, updated_at_ms) VALUES ('dev.fixture', 1, '{"step":10}', 1);
            INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('m1', 'dev.fixture', 1, 2, 'completed', 1);
            """)

        try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(try SQL.tables(database).contains("notifications"))
        #expect(try SQL.strings(database, "SELECT payload_json FROM module_settings") == [#"{"step":10}"#])
        #expect(try SQL.strings(database, "SELECT state FROM module_migrations") == ["completed"])
    }

    @Test func aWorkspaceFromTheFirstModuleBuildGainsTheSessionsTableWithItsRowsUntouched() async throws {
        let (service, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        // What an ISA-17/18/19 build left: v1 and v2, with a saved module choice.
        try SQL.exec(database, """
            DROP TABLE module_sessions;
            DROP TABLE module_migrations;
            DROP TABLE notifications;
            DROP TABLE shell_settings;
            DELETE FROM grdb_migrations WHERE identifier IN ('workspace-v3-sessions', 'workspace-v4-module-migrations', 'workspace-v5-notifications', 'workspace-v6-shell-settings');
            INSERT INTO module_state (module_id, enabled, updated_at_ms) VALUES ('dev.fixture', 0, 1);
            """)

        try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(try SQL.tables(database).contains("module_sessions"))
        #expect(try SQL.strings(database, "SELECT module_id || ':' || enabled FROM module_state") == ["dev.fixture:0"])
    }

    /// ISA-32: with no `auto_lock` row (the account never chose), the default is Immediate.
    @Test func autoLockIsKeptPerAccountAcrossReopeningAndDefaultsToImmediate() async throws {
        let (service, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        #expect(try SQL.strings(database, "SELECT value FROM shell_settings WHERE key = 'auto_lock'").isEmpty)
        #expect(try await service.autoLock(accountID: "user_server", workspaceID: Self.workspaceID) == .immediate)

        try await service.setAutoLock(.oneHour, accountID: "user_server", workspaceID: Self.workspaceID)
        let reopened = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials())

        #expect(try await reopened.autoLock(accountID: "user_server", workspaceID: Self.workspaceID) == .oneHour)
        #expect(try SQL.strings(database, "SELECT value FROM shell_settings WHERE key = 'auto_lock'") == ["oneHour"])
    }

    @Test func anUnknownAutoLockValueFallsBackToTheDefaultInsteadOfFailingTheUnlock() async throws {
        let (service, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try SQL.exec(database, "INSERT INTO shell_settings (key, value, updated_at_ms) VALUES ('auto_lock', 'everyTuesday', 1)")

        #expect(try await service.autoLock(accountID: "user_server", workspaceID: Self.workspaceID) == .immediate)
    }

    @Test func anotherAccountCannotReadOrChangeThisAccountsAutoLock() async throws {
        let (service, root, _) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }

        await #expect(throws: LocalSetupError.self) { try await service.setAutoLock(.never, accountID: "someone_else", workspaceID: Self.workspaceID) }
        await #expect(throws: LocalSetupError.self) { try await service.autoLock(accountID: "someone_else", workspaceID: Self.workspaceID) }
    }

    @Test func aNewWorkspaceHasTheModuleTablesFromTheStart() async throws {
        let (_, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try SQL.tables(database).isSuperset(of: ["module_state", "module_settings"]))
    }

    @Test func openingTwiceDoesNotChangeTheSchemaAgain() async throws {
        let (service, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try SQL.exec(database, "INSERT INTO module_state (module_id, enabled, last_release_version, updated_at_ms) VALUES ('dev.fixture', 0, '1.0.0', 1)")

        try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)

        #expect(try SQL.strings(database, "SELECT module_id || ':' || enabled FROM module_state") == ["dev.fixture:0"])
    }

    /// Migrate-on-open must not turn a shell database that never had the workspace schema into a fresh-looking one.
    @Test func aShellDatabaseWithoutTheWorkspaceSchemaIsReportedDamagedAndLeftAlone() async throws {
        let (service, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: database)
        try SQL.exec(database, "CREATE TABLE unrelated (x INTEGER)")

        await #expect(throws: LocalSetupError.damagedWorkspace) {
            try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }
        #expect(try SQL.tables(database) == ["unrelated"])
    }

    /// Found in the PR #13 review: the migration used to run before the account check, changing a file it was about to call damaged.
    @Test func aShellDatabaseForAnotherAccountIsRejectedWithoutBeingMigrated() async throws {
        let (service, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        try SQL.exec(database, """
            DROP TABLE module_state;
            DROP TABLE module_settings;
            DROP TABLE module_sessions;
            DROP TABLE module_migrations;
            DROP TABLE notifications;
            DROP TABLE shell_settings;
            DELETE FROM grdb_migrations WHERE identifier IN ('workspace-v2-modules', 'workspace-v3-sessions', 'workspace-v4-module-migrations', 'workspace-v5-notifications', 'workspace-v6-shell-settings');
            UPDATE workspace_metadata SET workos_user_id = 'another_user';
            """)

        await #expect(throws: LocalSetupError.damagedWorkspace) {
            try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }
        #expect(try SQL.tables(database) == ["workspace_metadata"])
        #expect(try SQL.strings(database, "SELECT identifier FROM grdb_migrations") == ["workspace-v1"])
    }

    @Test func firstSetupFinishesAShellDatabaseACrashLeftEmpty() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa17-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { Self.workspaceID })
        _ = try await service.prepare(accountID: "user_server")
        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")
        try FileManager.default.removeItem(at: database)
        FileManager.default.createFile(atPath: database.path, contents: Data())

        #expect(try await service.prepare(accountID: "user_server") == .needsPIN(workspaceID: Self.workspaceID))
        #expect(try SQL.tables(database).isSuperset(of: ["workspace_metadata", "module_state", "module_settings"]))
    }

    @Test func moduleStateRejectsValuesOutsideItsRules() async throws {
        let (_, root, database) = try await readyWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: SQL.Failure.self) {
            try SQL.exec(database, "INSERT INTO module_state (module_id, enabled, updated_at_ms) VALUES ('dev.fixture', 2, 1)")
        }
        #expect(throws: SQL.Failure.self) {
            try SQL.exec(database, "INSERT INTO module_settings (module_id, schema_version, payload_json, updated_at_ms) VALUES ('dev.fixture', 0, '{}', 1)")
        }
    }
}

/// Raw SQLite access, so tests check what is really on disk rather than what the app's own code reads back.
enum SQL {
    struct Failure: Error { let message: String }

    static func exec(_ url: URL, _ sql: String) throws {
        try withConnection(url) { connection in
            var error: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(connection, sql, nil, nil, &error) == SQLITE_OK else {
                defer { sqlite3_free(error) }
                throw Failure(message: error.map { String(cString: $0) } ?? "unknown")
            }
        }
    }

    static func strings(_ url: URL, _ sql: String) throws -> [String] {
        try withConnection(url) { connection in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure(message: String(cString: sqlite3_errmsg(connection))) }
            defer { sqlite3_finalize(statement) }
            var values: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                values.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
            }
            return values
        }
    }

    static func tables(_ url: URL) throws -> Set<String> {
        Set(try strings(url, "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations'"))
    }

    private static func withConnection<T>(_ url: URL, _ body: (OpaquePointer?) throws -> T) throws -> T {
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK else { throw Failure(message: "open failed") }
        defer { sqlite3_close(connection) }
        return try body(connection)
    }
}
