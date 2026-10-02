import Foundation
import GRDB
import Security

nonisolated enum LocalSetupStatus: Equatable, Sendable {
    case needsPIN(workspaceID: String)
    case existingPINRequired(workspaceID: String)
}

nonisolated enum LocalSetupError: Error, Equatable {
    case invalidIdentity
    case invalidWorkspaceID
    case damagedWorkspace
    case missingCredential
    case invalidCredential
    case credentialAlreadyExists
    case invalidPIN
    /// The last-good copy could not be taken (for example, too little free space), so the migration was not attempted.
    case shellBackupFailed
    /// A shell database migration failed; it rolled back and the last-good copy is kept.
    case shellMigrationFailed
    /// A newer build migrated this account's shell database; this build refuses to run on it and keeps the backup.
    case shellNewerThanApp
    case noShellBackup
    /// The shell database failed its integrity check while its pre-migration copy was taken; nothing was migrated.
    case shellDatabaseCorrupt
    /// Forgot PIN saved the new verifier, but a later step failed, so the old retry count or lockout is still recorded.
    /// The new PIN is the one that works.
    case pinReplacedRetryStateKept

    /// Failures where putting back the last-good copy is the right fix. Anything else (a full disk, a transient read
    /// error, a newer build's data) leaves a live database that is fine or newer, and restoring would discard it.
    var restoreHelps: Bool { self == .shellMigrationFailed || self == .shellDatabaseCorrupt }

    /// A stable code for the recovery screen and the diagnostic log; never changes once shipped.
    var code: String {
        switch self {
        case .invalidIdentity: "invalid_identity"
        case .invalidWorkspaceID: "invalid_workspace_id"
        case .damagedWorkspace: "damaged_workspace"
        case .missingCredential: "missing_credential"
        case .invalidCredential: "invalid_credential"
        case .credentialAlreadyExists: "credential_already_exists"
        case .invalidPIN: "invalid_pin"
        case .shellBackupFailed: "shell_backup_failed"
        case .shellMigrationFailed: "shell_migration_failed"
        case .shellNewerThanApp: "shell_newer_than_app"
        case .noShellBackup: "no_shell_backup"
        case .shellDatabaseCorrupt: "shell_database_corrupt"
        case .pinReplacedRetryStateKept: "pin_replaced_retry_state_kept"
        }
    }
}

/// How long the app may stay in the background before it asks for the PIN again. Per account; a new process always asks.
nonisolated enum AutoLock: String, CaseIterable, Sendable {
    case immediate, fiveMinutes, thirtyMinutes, oneHour, never

    /// For an account that never chose (no `auto_lock` row), or whose stored value this build doesn't know (V1 spec).
    static let defaultValue = AutoLock.immediate

    /// Time away that locks; nil never locks while the process lives.
    var seconds: TimeInterval? {
        switch self {
        case .immediate: 0
        case .fiveMinutes: 5 * 60
        case .thirtyMinutes: 30 * 60
        case .oneHour: 60 * 60
        case .never: nil
        }
    }

    var label: String {
        switch self {
        case .immediate: "Immediately"
        case .fiveMinutes: "After 5 minutes"
        case .thirtyMinutes: "After 30 minutes"
        case .oneHour: "After 1 hour"
        case .never: "Never"
        }
    }
}

nonisolated struct PINCredential: Codable, Equatable, Sendable {
    let version: Int
    let workspaceID: String
    let salt: Data
    let rounds: UInt32
    let derivedVerifier: Data
    let createdAtMilliseconds: Int64
}

nonisolated protocol PINCredentialStoring: Sendable {
    func load(workspaceID: String) throws -> PINCredential?
    func add(_ credential: PINCredential) throws
    /// Forgot PIN only: puts this credential in place of the workspace's saved one in one step (adding it when none is
    /// saved), so the old verifier and the new one are never both missing.
    func replace(_ credential: PINCredential) throws
    /// Only when the account is erased; removing one that isn't there is not an error.
    func remove(workspaceID: String) throws
}

nonisolated struct RememberedAccount: Equatable, Sendable {
    let accountID: String
    let workspaceID: String
    /// The last email the server confirmed for this account; nil until one did.
    var email: String? = nil
}

/// One row of the account picker, named by `AccountDisplay.label`.
nonisolated struct RememberedAccountSummary: Equatable, Sendable, Identifiable {
    let accountID: String
    let workspaceID: String
    let createdAtMilliseconds: Int64
    var email: String? = nil
    var id: String { workspaceID }
    var label: String { AccountDisplay.label(accountID: accountID, email: email) }
}

/// How the picker and Settings name an account (ISA-38). The email is the one the Go API read from WorkOS for the
/// verified user, so two accounts can be told apart; it is only shown, never logged, put in diagnostics, or used as an
/// identifier. Without one, only the user ID's last 4 characters show.
nonisolated enum AccountDisplay {
    static func label(accountID: String, email: String?) -> String {
        normalizedEmail(email) ?? "Account ending \(accountID.suffix(4))"
    }

    /// Longest address RFC 5321 allows; anything longer is not a real email and is treated as missing.
    static let maximumEmailLength = 320

    /// Trimmed, or nil when there is nothing sensible to show (blank or over `maximumEmailLength`).
    static func normalizedEmail(_ email: String?) -> String? {
        guard let trimmed = email?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              trimmed.count <= maximumEmailLength else { return nil }
        return trimmed
    }
}

nonisolated enum PINUnlockResult: Equatable, Sendable {
    case unlocked
    case wrongPIN
    case lockedOut(retryAfterMilliseconds: Int64)
}

nonisolated protocol LocalSetupServicing: Sendable {
    /// `email` is the one this bootstrap's server answer carried. It is saved on the account's registry row; nil keeps
    /// the email already saved, so a failed server lookup never blanks the picker label.
    func prepare(accountID: String, email: String?) async throws -> LocalSetupStatus
    func createPIN(accountID: String, workspaceID: String, pin: String) async throws
    /// The ready local account for this WorkOS user. Reads the global registry and the Keychain PIN verifier, and may mark
    /// an interrupted setup ready in the registry; never opens an account's shell database.
    func rememberedAccount(accountID: String) async throws -> RememberedAccount?
    /// Time left on an active lockout, without counting an attempt; nil when the gate is open. Saves the lockout against
    /// the current boot, as a refused unlock does, so a lockout carried over a reboot counts down from this check.
    func lockoutRemaining(accountID: String, workspaceID: String) async throws -> Int64?
    /// Checks the PIN against the Keychain verifier and the persisted retry state; never opens the shell database.
    func unlock(accountID: String, workspaceID: String, pin: String) async throws -> PINUnlockResult
    /// Forgot PIN, after the server verified the emailed code: replaces only this ready account's PIN verifier and clears
    /// its failed attempts and lockout. The workspace, its modules' data, and every other account stay as they are.
    func replacePIN(accountID: String, workspaceID: String, pin: String) async throws
    /// Opens and validates the account's shell database. Callers run this only after the PIN gate.
    func openWorkspace(accountID: String, workspaceID: String) async throws
    /// Whether a last-good copy of the account's shell database exists to restore.
    func hasShellBackup(accountID: String, workspaceID: String) async -> Bool
    /// Puts the last-good copy back. The current database is moved aside, never deleted.
    func restoreShellBackup(accountID: String, workspaceID: String) async throws
    /// The account's auto-lock choice; the default when none was made. Only after `openWorkspace`.
    func autoLock(accountID: String, workspaceID: String) async throws -> AutoLock
    func setAutoLock(_ value: AutoLock, accountID: String, workspaceID: String) async throws
    func rememberedAccounts() async throws -> [RememberedAccountSummary]
    /// The email saved for this account. Reads only: it finishes no erasure and changes no account row. Nil when none is saved.
    func savedEmail(accountID: String) async -> String?
    /// Saves a newly confirmed email on the account's existing registry row. Unlike `prepare`, it never creates an
    /// account, the registry, or a workspace: no row (an erased account, say) means nothing happens. A blank email keeps
    /// the saved one.
    func saveEmail(accountID: String, email: String?) async throws
    /// Removes one account's local data. Only after the user confirmed it, naming the account.
    func eraseAccount(accountID: String, workspaceID: String) async throws
}

actor LocalAccountSetupService: LocalSetupServicing {
    private let rootURL: URL
    private let credentialStore: any PINCredentialStoring
    private let pinHasher: any PINHashing
    private let makeWorkspaceID: @Sendable () throws -> String
    private let nowMilliseconds: @Sendable () -> Int64
    private let bootClock: BootClock
    /// Migrations appended after the real ones. Tests use it to stand in for a future release's migration, including a failing one.
    private let extraWorkspaceMigrations: [(identifier: String, migrate: @Sendable (Database) throws -> Void)]
    /// Shapes the backup a migration takes. Tests use it to simulate low free space or a kill midway.
    private let configureBackup: @Sendable (inout ShellDatabaseBackup) -> Void

    init(
        rootURL: URL,
        credentialStore: any PINCredentialStoring,
        pinHasher: any PINHashing = PBKDF2PINHasher(),
        makeWorkspaceID: @escaping @Sendable () throws -> String = { try ULID.new() },
        nowMilliseconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        bootClock: BootClock = .system,
        extraWorkspaceMigrations: [(identifier: String, migrate: @Sendable (Database) throws -> Void)] = [],
        configureBackup: @escaping @Sendable (inout ShellDatabaseBackup) -> Void = { _ in }
    ) {
        self.rootURL = rootURL
        self.credentialStore = credentialStore
        self.pinHasher = pinHasher
        self.makeWorkspaceID = makeWorkspaceID
        self.nowMilliseconds = nowMilliseconds
        self.bootClock = bootClock
        self.extraWorkspaceMigrations = extraWorkspaceMigrations
        self.configureBackup = configureBackup
    }

    /// Puts the last-good copy of a ready account's `shell.sqlite` back, moving the current files aside. Never automatic:
    /// only the recovery screen calls it, after the user chooses to. The caller must have stopped the module host first:
    /// a connection still open on the old file would keep writing to the copy that was moved aside.
    func restoreShellBackup(accountID: String, workspaceID: String) throws {
        _ = try openReadyAccountRegistry(accountID: accountID, workspaceID: workspaceID)
        try ShellDatabaseBackup(databaseURL: shellDatabaseURL(workspaceID)).restore(stamp: String(nowMilliseconds()))
    }

    func autoLock(accountID: String, workspaceID: String) throws -> AutoLock {
        let queue = try openedShellDatabase(accountID: accountID, workspaceID: workspaceID)
        let stored = try queue.read { try String.fetchOne($0, sql: "SELECT value FROM shell_settings WHERE key = 'auto_lock'") }
        // An unknown value (from a newer build, say) falls back to the default rather than failing the unlock.
        return stored.flatMap(AutoLock.init(rawValue:)) ?? .defaultValue
    }

    func setAutoLock(_ value: AutoLock, accountID: String, workspaceID: String) throws {
        let queue = try openedShellDatabase(accountID: accountID, workspaceID: workspaceID)
        let now = nowMilliseconds()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO shell_settings (key, value, updated_at_ms) VALUES ('auto_lock', ?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at_ms = excluded.updated_at_ms
                """, arguments: [value.rawValue, now])
        }
    }

    /// The account's shell database, already validated by `openWorkspace`; never created here.
    private func openedShellDatabase(accountID: String, workspaceID: String) throws -> DatabaseQueue {
        _ = try openReadyAccountRegistry(accountID: accountID, workspaceID: workspaceID)
        let url = shellDatabaseURL(workspaceID)
        guard FileManager.default.fileExists(atPath: url.path) else { throw LocalSetupError.damagedWorkspace }
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        return try DatabaseQueue(path: url.path, configuration: configuration)
    }

    func hasShellBackup(accountID: String, workspaceID: String) -> Bool {
        guard ULID.isCanonical(workspaceID) else { return false }
        return FileManager.default.fileExists(atPath: ShellDatabaseBackup(databaseURL: shellDatabaseURL(workspaceID)).backupURL.path)
    }

    private var registryURL: URL { rootURL.appendingPathComponent("global.sqlite") }

    func prepare(accountID: String, email: String? = nil) throws -> LocalSetupStatus {
        guard !accountID.isEmpty else { throw LocalSetupError.invalidIdentity }
        let email = AccountDisplay.normalizedEmail(email)
        try prepareRoot()
        // Before the account lookup: an interrupted erase of this same account must not come back as a damaged workspace.
        finishErasures()
        let globalURL = registryURL
        if !FileManager.default.fileExists(atPath: globalURL.path),
           let entries = try? FileManager.default.contentsOfDirectory(atPath: rootURL.appendingPathComponent("Accounts").path),
           !entries.isEmpty {
            throw LocalSetupError.damagedWorkspace
        }
        let registry = try openRegistry(at: globalURL)
        let account: AccountRow = try registry.write { db in
            if let row = try AccountRow.load(db, accountID: accountID) {
                if let email {
                    try db.execute(sql: "UPDATE local_accounts SET email = ? WHERE workspace_id = ?", arguments: [email, row.workspaceID])
                }
                return row
            }
            let workspaceID = try makeWorkspaceID()
            guard ULID.isCanonical(workspaceID) else { throw LocalSetupError.invalidWorkspaceID }
            let created = nowMilliseconds()
            try db.execute(sql: "INSERT INTO local_accounts (workspace_id, workos_user_id, setup_state, created_at_ms, last_used_at_ms, email) VALUES (?, ?, 'pending_pin', ?, ?, ?)", arguments: [workspaceID, accountID, created, created, email])
            return AccountRow(workspaceID: workspaceID, accountID: accountID, state: .pendingPIN, createdAtMilliseconds: created)
        }
        if let ready = try readyAccountWithSavedPIN(account, registry: registry) {
            return .existingPINRequired(workspaceID: ready.workspaceID)
        }
        guard account.state == .pendingPIN else { throw LocalSetupError.missingCredential }
        try prepareAndValidateWorkspace(account, allowCreation: true)
        return .needsPIN(workspaceID: account.workspaceID)
    }

    func createPIN(accountID: String, workspaceID: String, pin: String) throws {
        guard PINInput.isValid(pin) else { throw LocalSetupError.invalidPIN }
        guard ULID.isCanonical(workspaceID) else { throw LocalSetupError.invalidWorkspaceID }
        let registry = try openRegistry(at: registryURL)
        guard let account = try registry.read({ try AccountRow.load($0, accountID: accountID) }),
              account.workspaceID == workspaceID, account.state == .pendingPIN else {
            throw LocalSetupError.damagedWorkspace
        }
        try prepareAndValidateWorkspace(account, allowCreation: false)
        guard try credentialStore.load(workspaceID: workspaceID) == nil else {
            throw LocalSetupError.credentialAlreadyExists
        }
        let credential = try pinHasher.create(pin: pin, workspaceID: workspaceID, createdAtMilliseconds: nowMilliseconds())
        guard credential.isWellFormed else { throw LocalSetupError.invalidCredential }
        try credentialStore.add(credential)
        guard try credentialStore.load(workspaceID: workspaceID) == credential else {
            throw LocalSetupError.invalidCredential
        }
        try registry.write { db in
            try db.execute(sql: "UPDATE local_accounts SET setup_state = 'ready', last_used_at_ms = ? WHERE workspace_id = ? AND workos_user_id = ? AND setup_state = 'pending_pin'", arguments: [nowMilliseconds(), workspaceID, accountID])
            guard db.changesCount == 1 else { throw LocalSetupError.damagedWorkspace }
        }
    }

    /// Every account set up on this iPhone, for the account picker: identifiers, dates, and the saved email.
    func rememberedAccounts() throws -> [RememberedAccountSummary] {
        finishErasures()
        guard FileManager.default.fileExists(atPath: registryURL.path) else { return [] }
        return try openRegistry(at: registryURL).read { db in
            try Row.fetchAll(db, sql: "SELECT workspace_id, workos_user_id, created_at_ms, email FROM local_accounts WHERE setup_state = 'ready' ORDER BY last_used_at_ms DESC").compactMap { row in
                guard let workspaceID = row["workspace_id"] as String?, ULID.isCanonical(workspaceID), let accountID = row["workos_user_id"] as String?, let created = row["created_at_ms"] as Int64? else { return nil }
                return RememberedAccountSummary(accountID: accountID, workspaceID: workspaceID, createdAtMilliseconds: created, email: row["email"])
            }
        }
    }

    func savedEmail(accountID: String) -> String? {
        guard FileManager.default.fileExists(atPath: registryURL.path),
              let registry = try? openRegistry(at: registryURL) else { return nil }
        return (try? registry.read { try AccountRow.load($0, accountID: accountID) })??.email
    }

    func saveEmail(accountID: String, email: String?) throws {
        guard let email = AccountDisplay.normalizedEmail(email), FileManager.default.fileExists(atPath: registryURL.path) else { return }
        try openRegistry(at: registryURL).write { db in
            try db.execute(sql: "UPDATE local_accounts SET email = ? WHERE workos_user_id = ?", arguments: [email, accountID])
        }
    }

    /// Removes one account from this iPhone: its workspace folder (shell database, backup, module data), PIN verifier,
    /// retry state, and registry row. Nothing of any other account is touched. The folder is renamed `.erasing-<id>` first,
    /// which marks the intent; whatever a crash leaves after that is finished by `finishErasures()` on the next launch.
    func eraseAccount(accountID: String, workspaceID: String) throws {
        let registry = try openReadyAccountRegistry(accountID: accountID, workspaceID: workspaceID)
        let folder = WorkspaceLayout.directory(root: rootURL, workspaceID: workspaceID)
        let erasing = erasingURL(workspaceID)
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.moveItem(at: folder, to: erasing)
        }
        try finishErasure(workspaceID: workspaceID, registry: registry)
    }

    private func erasingURL(_ workspaceID: String) -> URL {
        rootURL.appendingPathComponent("Accounts", isDirectory: true).appendingPathComponent(".erasing-\(workspaceID)", isDirectory: true)
    }

    private func finishErasure(workspaceID: String, registry: DatabaseQueue) throws {
        try registry.write { db in
            try db.execute(sql: "DELETE FROM pin_retry_state WHERE workspace_id = ?", arguments: [workspaceID])
            try db.execute(sql: "DELETE FROM local_accounts WHERE workspace_id = ?", arguments: [workspaceID])
        }
        try credentialStore.remove(workspaceID: workspaceID)
        let erasing = erasingURL(workspaceID)
        if FileManager.default.fileExists(atPath: erasing.path) {
            try FileManager.default.removeItem(at: erasing)
        }
    }

    /// Finishes erasures a crash interrupted. A `.erasing-<id>` folder only exists once the user chose to erase. Best
    /// effort, one leftover at a time: a leftover that can't be finished now is tried again next time, and never stops
    /// any account from signing in or the picker from listing the others (ISA-31 review).
    private func finishErasures() {
        let accounts = rootURL.appendingPathComponent("Accounts", isDirectory: true)
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: accounts.path)) ?? []).compactMap { name -> String? in
            guard name.hasPrefix(".erasing-") else { return nil }
            let workspaceID = String(name.dropFirst(".erasing-".count))
            return ULID.isCanonical(workspaceID) ? workspaceID : nil
        }
        guard !leftovers.isEmpty, FileManager.default.fileExists(atPath: registryURL.path),
              let registry = try? openRegistry(at: registryURL) else { return }
        for workspaceID in leftovers { try? finishErasure(workspaceID: workspaceID, registry: registry) }
    }

    func rememberedAccount(accountID: String) throws -> RememberedAccount? {
        finishErasures()
        guard FileManager.default.fileExists(atPath: registryURL.path) else { return nil }
        let registry = try openRegistry(at: registryURL)
        guard let account = try registry.read({ try AccountRow.load($0, accountID: accountID) }) else { return nil }
        // An interrupted setup (PIN saved, row still pending) is finished here exactly as prepare() would, so an offline
        // relaunch still reaches the gate. A ready row whose verifier is missing is still returned; unlock() reports it.
        if let ready = try readyAccountWithSavedPIN(account, registry: registry) {
            return RememberedAccount(accountID: ready.accountID, workspaceID: ready.workspaceID, email: ready.email)
        }
        return account.state == .ready ? RememberedAccount(accountID: account.accountID, workspaceID: account.workspaceID, email: account.email) : nil
    }

    /// Shared by prepare() and rememberedAccount(): for an account with a saved PIN, check the ID, the PIN, and that the
    /// workspace file exists (without opening it), then mark a pending row ready. Returns nil when no PIN is saved.
    private func readyAccountWithSavedPIN(_ account: AccountRow, registry: DatabaseQueue) throws -> AccountRow? {
        guard ULID.isCanonical(account.workspaceID) else { throw LocalSetupError.invalidWorkspaceID }
        guard let credential = try credentialStore.load(workspaceID: account.workspaceID) else { return nil }
        _ = try credential.validated(for: account.workspaceID)
        // A restore a kill interrupted can leave no file under the live name until it is finished.
        try ShellDatabaseBackup(databaseURL: shellDatabaseURL(account.workspaceID)).finishInterruptedRestore()
        guard FileManager.default.fileExists(atPath: shellDatabaseURL(account.workspaceID).path) else { throw LocalSetupError.damagedWorkspace }
        if account.state == .pendingPIN {
            try registry.write { db in
                try db.execute(sql: "UPDATE local_accounts SET setup_state = 'ready' WHERE workspace_id = ? AND setup_state = 'pending_pin'", arguments: [account.workspaceID])
            }
        }
        return AccountRow(workspaceID: account.workspaceID, accountID: account.accountID, state: .ready, createdAtMilliseconds: account.createdAtMilliseconds, email: account.email)
    }

    func unlock(accountID: String, workspaceID: String, pin: String) throws -> PINUnlockResult {
        guard PINInput.isValid(pin) else { throw LocalSetupError.invalidPIN }
        let registry = try openReadyAccountRegistry(accountID: accountID, workspaceID: workspaceID)
        guard let credential = try credentialStore.load(workspaceID: workspaceID) else { throw LocalSetupError.missingCredential }
        _ = try credential.validated(for: workspaceID)

        // Record the attempt, and any lockout it triggers, before hashing so that ending the process mid-check cannot skip counting.
        let gate: UnlockGate = try registry.write { db in
            let now = currentReading()
            var retry = try RetryState.load(db, workspaceID: workspaceID)
            if let remaining = try retry.reanchorActiveLockout(db, workspaceID: workspaceID, now: now) {
                return .refused(retryAfterMilliseconds: remaining)
            }
            retry.failedAttempts += 1
            let duration = PINLockoutPolicy.lockoutMilliseconds(afterFailures: retry.failedAttempts)
            retry.lockout = duration.map { PINLockout(startedAt: now, durationMilliseconds: $0) }
            try retry.save(db, workspaceID: workspaceID)
            return .recorded(lockoutMilliseconds: duration)
        }

        switch gate {
        case .refused(let remaining):
            return .lockedOut(retryAfterMilliseconds: remaining)
        case .recorded(let lockout):
            guard try pinHasher.matches(pin: pin, credential: credential) else {
                return lockout.map { .lockedOut(retryAfterMilliseconds: $0) } ?? .wrongPIN
            }
            try registry.write { db in
                try db.execute(sql: "DELETE FROM pin_retry_state WHERE workspace_id = ?", arguments: [workspaceID])
                try db.execute(sql: "UPDATE local_accounts SET last_used_at_ms = ? WHERE workspace_id = ?", arguments: [nowMilliseconds(), workspaceID])
            }
            return .unlocked
        }
    }

    /// Two writes in a fixed order, because the Keychain and the registry can't share a transaction: the new verifier
    /// first (one atomic Keychain update), then the retry state is deleted. A crash between them leaves the new PIN valid
    /// with the old count or lockout still recorded: the person waits it out or runs Forgot PIN again, and the old PIN
    /// works nowhere. The other order could leave the old PIN with its failed attempts forgotten, which hands a guesser
    /// a fresh set of tries. Never opens the shell database or touches the workspace folder.
    func replacePIN(accountID: String, workspaceID: String, pin: String) throws {
        guard PINInput.isValid(pin) else { throw LocalSetupError.invalidPIN }
        let registry = try openReadyAccountRegistry(accountID: accountID, workspaceID: workspaceID)
        let credential = try pinHasher.create(pin: pin, workspaceID: workspaceID, createdAtMilliseconds: nowMilliseconds())
        guard credential.isWellFormed else { throw LocalSetupError.invalidCredential }
        try credentialStore.replace(credential)
        // From here the new PIN is in the Keychain, so a later failure must not tell the person it wasn't saved. A
        // read-back that answers with something else still means the write didn't take.
        let readBack: PINCredential?
        do {
            readBack = try credentialStore.load(workspaceID: workspaceID)
        } catch {
            throw LocalSetupError.pinReplacedRetryStateKept
        }
        guard readBack == credential else { throw LocalSetupError.invalidCredential }
        do {
            try registry.write { db in
                try db.execute(sql: "DELETE FROM pin_retry_state WHERE workspace_id = ?", arguments: [workspaceID])
                try db.execute(sql: "UPDATE local_accounts SET last_used_at_ms = ? WHERE workspace_id = ?", arguments: [nowMilliseconds(), workspaceID])
            }
        } catch {
            throw LocalSetupError.pinReplacedRetryStateKept
        }
    }

    func lockoutRemaining(accountID: String, workspaceID: String) throws -> Int64? {
        let registry = try openReadyAccountRegistry(accountID: accountID, workspaceID: workspaceID)
        return try registry.write { db in
            var retry = try RetryState.load(db, workspaceID: workspaceID)
            return try retry.reanchorActiveLockout(db, workspaceID: workspaceID, now: currentReading())
        }
    }

    private func currentReading() -> ClockReading {
        ClockReading(wallMilliseconds: nowMilliseconds(), bootID: bootClock.bootID(), uptimeMilliseconds: bootClock.uptimeMilliseconds())
    }

    func openWorkspace(accountID: String, workspaceID: String) throws {
        let registry = try openReadyAccountRegistry(accountID: accountID, workspaceID: workspaceID)
        guard let account = try registry.read({ try AccountRow.load($0, accountID: accountID) }) else { throw LocalSetupError.damagedWorkspace }
        try prepareAndValidateWorkspace(account, allowCreation: false)
    }

    private func openReadyAccountRegistry(accountID: String, workspaceID: String) throws -> DatabaseQueue {
        guard ULID.isCanonical(workspaceID) else { throw LocalSetupError.invalidWorkspaceID }
        guard FileManager.default.fileExists(atPath: registryURL.path) else { throw LocalSetupError.damagedWorkspace }
        let registry = try openRegistry(at: registryURL)
        guard let account = try registry.read({ try AccountRow.load($0, accountID: accountID) }),
              account.workspaceID == workspaceID, account.state == .ready else {
            throw LocalSetupError.damagedWorkspace
        }
        return registry
    }

    private func shellDatabaseURL(_ workspaceID: String) -> URL {
        WorkspaceLayout.directory(root: rootURL, workspaceID: workspaceID).appendingPathComponent(WorkspaceLayout.shellDatabaseName)
    }

    private func prepareRoot() throws {
        let files = FileManager.default
        try files.createDirectory(at: rootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var root = rootURL
        try root.setResourceValues(values)
        try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: rootURL.path)
        let accountsURL = rootURL.appendingPathComponent("Accounts", isDirectory: true)
        try files.createDirectory(at: accountsURL, withIntermediateDirectories: true)
        try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: accountsURL.path)
    }

    /// The global registry, `global.sqlite`. It and every file beside it get `.complete` Data Protection here (and the
    /// root folder in `prepareRoot`), so the saved emails are unreadable while the iPhone is locked; the root is also
    /// excluded from backup. Covered by `entireStoreIsExcludedFromBackupAndProtected`.
    private func openRegistry(at url: URL) throws -> DatabaseQueue {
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

    private func prepareAndValidateWorkspace(_ account: AccountRow, allowCreation: Bool) throws {
        let databaseURL = shellDatabaseURL(account.workspaceID)
        let directory = databaseURL.deletingLastPathComponent()
        let files = FileManager.default
        if !allowCreation { try ShellDatabaseBackup(databaseURL: databaseURL).finishInterruptedRestore() }
        let exists = files.fileExists(atPath: databaseURL.path)
        if !allowCreation && !exists { throw LocalSetupError.damagedWorkspace }
        if allowCreation && !exists {
            if files.fileExists(atPath: directory.path),
               !((try files.contentsOfDirectory(atPath: directory.path)).isEmpty) {
                throw LocalSetupError.damagedWorkspace
            }
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path)
        if exists {
            try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: databaseURL.path)
        }
        // GRDB reads the file as it opens it, so a corrupt one fails here already.
        let queue = try Self.mappingCorruption { try DatabaseQueue(path: databaseURL.path) }
        let migrator = Self.workspaceMigrator(for: account, extra: extraWorkspaceMigrations)
        var backup = ShellDatabaseBackup(databaseURL: databaseURL)
        configureBackup(&backup)
        var migrating = false
        if !allowCreation {
            // Outside first setup the database must already be this account's workspace before anything writes to it.
            // Migrating a foreign or emptied file would make it look like a fresh workspace, or change a file about to be reported as damaged.
            let isWorkspace = try Self.mappingCorruption {
                try queue.read({ try migrator.appliedIdentifiers($0) }).contains("workspace-v1") && Self.hasMetadata(of: account, in: queue)
            }
            guard isWorkspace else { throw LocalSetupError.damagedWorkspace }
            // A newer build migrated this database. This build ignores what it doesn't know, so it must not run on it or touch the backup.
            guard !(try queue.read { try migrator.hasBeenSuperseded($0) }) else { throw LocalSetupError.shellNewerThanApp }
            let marker = backup.readMarker()
            migrating = !(try queue.read { try migrator.hasCompletedMigrations($0) })
            if migrating {
                // A release adds migrations: keep a checked last-good copy first. If it can't be taken, nothing is migrated.
                // Only a finished migration (`migrated`) may be replaced by a fresh copy. After an unresolved or unreadable one,
                // the existing backup is from before that attempt and is the last good copy, so it is kept.
                if marker == .finished || !FileManager.default.fileExists(atPath: backup.backupURL.path) {
                    try backup.take(from: queue)
                }
                try backup.writeMarker(.migrating)
            } else if marker == .unresolved || marker == .unreadable {
                // Every step committed earlier but the result was never confirmed (for example, it failed its check): check again before use.
                guard try backup.checkIntegrity(queue) else { throw LocalSetupError.shellMigrationFailed }
                try backup.writeMarker(.migrated)
            }
        }
        // First setup may meet a file a crash left empty, and finishing its migration there is safe because nothing else has used it yet.
        do {
            try migrator.migrate(queue)
            if migrating, try !backup.checkIntegrity(queue) { throw LocalSetupError.shellMigrationFailed }
        } catch {
            // GRDB rolls back only the failing step; earlier steps stay applied. The marker stays `migrating`, so the backup
            // from before this release is never replaced by the partly migrated database.
            throw migrating ? LocalSetupError.shellMigrationFailed : error
        }
        guard try Self.hasMetadata(of: account, in: queue) else { throw LocalSetupError.damagedWorkspace }
        // The backup is kept until the next release's migration replaces it: one small extra copy, never deleted automatically.
        if migrating { try? backup.writeMarker(.migrated) }
        try protectExistingFiles(in: directory)
    }

    /// A file SQLite reports as corrupt or not a database is the one case where the last-good copy is the fix, so it gets
    /// its own error; anything else stays as it was (ISA-29 delta review).
    private static func mappingCorruption<T>(_ work: () throws -> T) throws -> T {
        do {
            return try work()
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB {
            throw LocalSetupError.shellDatabaseCorrupt
        }
    }

    private static func hasMetadata(of account: AccountRow, in queue: DatabaseQueue) throws -> Bool {
        try queue.read { db in
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workspace_metadata")
            guard count == 1, let row = try Row.fetchOne(db, sql: "SELECT singleton_id, workspace_id, workos_user_id, created_at_ms FROM workspace_metadata") else { return false }
            let singletonID: Int? = row["singleton_id"]
            let workspaceID: String? = row["workspace_id"]
            let accountID: String? = row["workos_user_id"]
            let createdAt: Int64? = row["created_at_ms"]
            return singletonID == 1 && workspaceID == account.workspaceID && accountID == account.accountID && createdAt == account.createdAtMilliseconds
        }
    }

    /// Ordered, additive `shell.sqlite` migrations. Never edit an applied migration; add a new one.
    private static func workspaceMigrator(for account: AccountRow, extra: [(identifier: String, migrate: @Sendable (Database) throws -> Void)] = []) -> DatabaseMigrator {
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

    private func protectExistingFiles(in directory: URL) throws {
        let files = FileManager.default
        for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
        }
    }
}

private nonisolated enum UnlockGate {
    case refused(retryAfterMilliseconds: Int64)
    case recorded(lockoutMilliseconds: Int64?)
}

private nonisolated struct RetryState {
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

private nonisolated enum AccountSetupState: String {
    case pendingPIN = "pending_pin"
    case ready
}

private nonisolated struct AccountRow {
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

extension ULID {
    nonisolated static func isCanonical(_ value: String) -> Bool {
        let characters = Array(value.utf8)
        guard characters.count == 26, let first = characters.first, first >= 48, first <= 55 else { return false }
        let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
        return characters.allSatisfy { alphabet.contains($0) }
    }
}

/// Paths inside a local workspace, shared by the setup service and the module host.
nonisolated enum WorkspaceLayout {
    static let shellDatabaseName = "shell.sqlite"

    static func directory(root: URL, workspaceID: String) -> URL {
        root.appendingPathComponent("Accounts", isDirectory: true).appendingPathComponent(workspaceID, isDirectory: true)
    }
}
