import GRDB

extension LocalAccountSetupService {
    /// Ordered, additive `shell.sqlite` migrations. Never edit an applied migration; add a new one.
    static func workspaceMigrator(for account: AccountRow, extra: [(identifier: String, migrate: @Sendable (Database) throws -> Void)] = []) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("workspace-v1") { db in
            try db.execute(sql: """
                CREATE TABLE workspace_metadata (
                    singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
                    workspace_id TEXT NOT NULL,
                    workos_user_id TEXT NOT NULL,
                    created_at_ms INTEGER NOT NULL
                )
                """)
            try db.execute(sql: "INSERT INTO workspace_metadata (singleton_id, workspace_id, workos_user_id, created_at_ms) VALUES (1, ?, ?, ?)", arguments: [account.workspaceID, account.accountID, account.createdAtMilliseconds])
        }
        migrator.registerMigration("workspace-v2-modules") { db in
            // One row per module the account has made a choice about. No row means the module's enabledByDefault applies.
            // Rows for modules missing from the current build are kept, so a later build that has the module again finds the choice.
            try db.execute(sql: """
                CREATE TABLE module_state (
                    module_id TEXT NOT NULL PRIMARY KEY,
                    enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
                    last_release_version TEXT,
                    updated_at_ms INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE module_settings (
                    module_id TEXT NOT NULL PRIMARY KEY,
                    schema_version INTEGER NOT NULL CHECK (schema_version >= 1),
                    payload_json TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL
                )
                """)
        }
        migrator.registerMigration("workspace-v3-sessions") { db in
            // Module sessions for Recents. Closed sessions are kept rather than deleted; V1 allows one open session per module.
            try db.execute(sql: """
                CREATE TABLE module_sessions (
                    session_id TEXT NOT NULL PRIMARY KEY,
                    module_id TEXT NOT NULL,
                    activity_title TEXT,
                    created_at_ms INTEGER NOT NULL,
                    last_active_at_ms INTEGER NOT NULL,
                    state TEXT NOT NULL CHECK (state IN ('open', 'closed'))
                )
                """)
            try db.execute(sql: "CREATE UNIQUE INDEX module_sessions_one_open_per_module ON module_sessions (module_id) WHERE state = 'open'")
        }
        migrator.registerMigration("workspace-v4-module-migrations") { db in
            // The module data migration journal. Recovery decides from the folders on disk; these rows only pair them up.
            try db.execute(sql: """
                CREATE TABLE module_migrations (
                    migration_id TEXT NOT NULL PRIMARY KEY,
                    module_id TEXT NOT NULL,
                    from_schema INTEGER NOT NULL,
                    to_schema INTEGER NOT NULL,
                    state TEXT NOT NULL CHECK (state IN ('started', 'switched', 'completed', 'failed')),
                    started_at_ms INTEGER NOT NULL,
                    finished_at_ms INTEGER,
                    error_code TEXT,
                    switched_launch TEXT,
                    confirmed_launch TEXT
                )
                """)
        }
        migrator.registerMigration("workspace-v5-notifications") { db in
            // The account's Notification Center. V1 has no delete or retention: rows are only added and marked read or unread.
            // Clear Module Data keeps them, so a module's history outlives its data.
            try db.execute(sql: """
                CREATE TABLE notifications (
                    notification_id TEXT NOT NULL PRIMARY KEY,
                    module_id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    body TEXT NOT NULL,
                    destination TEXT,
                    created_at_ms INTEGER NOT NULL,
                    read_at_ms INTEGER
                )
                """)
            // Newest first is (created_at_ms, rowid): rowid only grows because nothing is deleted, so it orders posts made in
            // the same millisecond, which ULIDs don't. An index on created_at_ms already carries rowid.
            try db.execute(sql: "CREATE INDEX notifications_newest_first ON notifications (created_at_ms)")
        }
        migrator.registerMigration("workspace-v6-shell-settings") { db in
            // The shell's own per-account choices, such as auto-lock. Module settings stay in module_settings.
            // Keys starting `module_clear.` are reserved for Clear Module Data's markers (ShellModuleWorkspace.clearMarkerPrefix).
            try db.execute(sql: """
                CREATE TABLE shell_settings (
                    key TEXT NOT NULL PRIMARY KEY,
                    value TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL
                )
                """)
        }
        for migration in extra { migrator.registerMigration(migration.identifier, migrate: migration.migrate) }
        return migrator
    }
}
