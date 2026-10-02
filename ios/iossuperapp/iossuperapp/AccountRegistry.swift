import Foundation
import GRDB

extension LocalAccountSetupService {
    /// The global registry, `global.sqlite`. It and every file beside it get `.complete` Data Protection here (and the
    /// root folder in `prepareRoot`), so the saved emails are unreadable while the iPhone is locked; the root is also
    /// excluded from backup. Covered by `entireStoreIsExcludedFromBackupAndProtected`.
    func openRegistry(at url: URL) throws -> DatabaseQueue {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        }
        let queue = try DatabaseQueue(path: url.path)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("registry-v1") { db in
            try db.execute(sql: """
                CREATE TABLE local_accounts (
                    workspace_id TEXT NOT NULL PRIMARY KEY,
                    workos_user_id TEXT NOT NULL UNIQUE,
                    setup_state TEXT NOT NULL CHECK (setup_state IN ('pending_pin', 'ready')),
                    created_at_ms INTEGER NOT NULL,
                    last_used_at_ms INTEGER NOT NULL
                )
                """)
        }
        migrator.registerMigration("registry-v2-pin-retry") { db in
            try db.execute(sql: """
                CREATE TABLE pin_retry_state (
                    workspace_id TEXT NOT NULL PRIMARY KEY REFERENCES local_accounts(workspace_id) ON DELETE CASCADE,
                    failed_attempts INTEGER NOT NULL CHECK (failed_attempts >= 0),
                    locked_at_ms INTEGER,
                    lockout_ms INTEGER CHECK (lockout_ms IS NULL OR lockout_ms > 0),
                    CHECK ((locked_at_ms IS NULL) = (lockout_ms IS NULL))
                )
                """)
        }
        migrator.registerMigration("registry-v3-pin-retry-boot-clock") { db in
            try db.execute(sql: "ALTER TABLE pin_retry_state ADD COLUMN locked_boot_id TEXT")
            try db.execute(sql: "ALTER TABLE pin_retry_state ADD COLUMN locked_at_uptime_ms INTEGER")
        }
        migrator.registerMigration("registry-v4-account-email") { db in
            // ISA-38: the picker's label. Rows from before stay NULL until the account's next successful bootstrap.
            try db.execute(sql: "ALTER TABLE local_accounts ADD COLUMN email TEXT")
        }
        try migrator.migrate(queue)
        try protectExistingFiles(in: rootURL)
        return queue
    }
}

nonisolated struct RetryState {
    var failedAttempts: Int
    var lockout: PINLockout?

    static func load(_ db: Database, workspaceID: String) throws -> RetryState {
        guard let row = try Row.fetchOne(db, sql: "SELECT failed_attempts, locked_at_ms, lockout_ms, locked_boot_id, locked_at_uptime_ms FROM pin_retry_state WHERE workspace_id = ?", arguments: [workspaceID]) else {
            return RetryState(failedAttempts: 0)
        }
        var state = RetryState(failedAttempts: row["failed_attempts"])
        if let lockedAt: Int64 = row["locked_at_ms"], let duration: Int64 = row["lockout_ms"] {
            // Boot ID and time since boot only count as a pair. Rows written before registry-v3 (or damaged rows)
            // missing either one fall back to the wall clock instead of measuring from zero.
            let uptime: Int64? = row["locked_at_uptime_ms"]
            let bootID: String? = uptime == nil ? nil : row["locked_boot_id"]
            state.lockout = PINLockout(startedAt: ClockReading(wallMilliseconds: lockedAt, bootID: bootID, uptimeMilliseconds: uptime ?? 0), durationMilliseconds: duration)
        }
        return state
    }

    /// The one lockout check shared by unlock() and lockoutRemaining(). Writes: it saves the running lockout re-anchored
    /// to this boot and returns the time left, or clears an expired lockout here (unsaved) and returns nil. Saving on every
    /// check matters: without it, a lockout carried over a reboot with a backward clock reads "no time passed" forever.
    mutating func reanchorActiveLockout(_ db: Database, workspaceID: String, now: ClockReading) throws -> Int64? {
        guard let active = lockout else { return nil }
        let remaining = active.remainingMilliseconds(at: now)
        guard remaining > 0 else {
            lockout = nil
            return nil
        }
        lockout = active.reanchored(at: now)
        try save(db, workspaceID: workspaceID)
        return remaining
    }

    func save(_ db: Database, workspaceID: String) throws {
        try db.execute(sql: """
            INSERT INTO pin_retry_state (workspace_id, failed_attempts, locked_at_ms, lockout_ms, locked_boot_id, locked_at_uptime_ms) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT (workspace_id) DO UPDATE SET failed_attempts = excluded.failed_attempts, locked_at_ms = excluded.locked_at_ms, lockout_ms = excluded.lockout_ms, locked_boot_id = excluded.locked_boot_id, locked_at_uptime_ms = excluded.locked_at_uptime_ms
            """, arguments: [workspaceID, failedAttempts, lockout?.startedAt.wallMilliseconds, lockout?.durationMilliseconds, lockout?.startedAt.bootID, lockout?.startedAt.uptimeMilliseconds])
    }
}

nonisolated struct AccountRow {
    let workspaceID: String
    let accountID: String
    let state: AccountSetupState
    let createdAtMilliseconds: Int64
    var email: String? = nil

    static func load(_ db: Database, accountID: String) throws -> AccountRow? {
        guard let row = try Row.fetchOne(db, sql: "SELECT workspace_id, workos_user_id, setup_state, created_at_ms, email FROM local_accounts WHERE workos_user_id = ?", arguments: [accountID]) else { return nil }
        let workspaceID: String? = row["workspace_id"]
        let storedAccountID: String? = row["workos_user_id"]
        let rawState: String? = row["setup_state"]
        let createdAt: Int64? = row["created_at_ms"]
        guard let workspaceID, let storedAccountID, let rawState,
              let state = AccountSetupState(rawValue: rawState), let createdAt,
              storedAccountID == accountID else {
            throw LocalSetupError.damagedWorkspace
        }
        return AccountRow(workspaceID: workspaceID, accountID: storedAccountID, state: state, createdAtMilliseconds: createdAt, email: row["email"])
    }
}
