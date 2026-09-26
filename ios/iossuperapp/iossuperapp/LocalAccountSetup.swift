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
}

nonisolated protocol LocalSetupServicing: Sendable {
    func prepare(accountID: String) async throws -> LocalSetupStatus
    func createPIN(accountID: String, workspaceID: String, pin: String) async throws
}

actor LocalAccountSetupService: LocalSetupServicing {
    private let rootURL: URL
    private let credentialStore: any PINCredentialStoring
    private let pinHasher: any PINHashing
    private let makeWorkspaceID: @Sendable () throws -> String
    private let nowMilliseconds: @Sendable () -> Int64

    init(
        rootURL: URL,
        credentialStore: any PINCredentialStoring,
        pinHasher: any PINHashing = PBKDF2PINHasher(),
        makeWorkspaceID: @escaping @Sendable () throws -> String = { try ULID.new() },
        nowMilliseconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }
    ) {
        self.rootURL = rootURL
        self.credentialStore = credentialStore
        self.pinHasher = pinHasher
        self.makeWorkspaceID = makeWorkspaceID
        self.nowMilliseconds = nowMilliseconds
    }

    func prepare(accountID: String) throws -> LocalSetupStatus {
        guard !accountID.isEmpty else { throw LocalSetupError.invalidIdentity }
        try prepareRoot()
        let globalURL = rootURL.appendingPathComponent("global.sqlite")
        if !FileManager.default.fileExists(atPath: globalURL.path),
           let entries = try? FileManager.default.contentsOfDirectory(atPath: rootURL.appendingPathComponent("Accounts").path),
           !entries.isEmpty {
            throw LocalSetupError.damagedWorkspace
        }
        let registry = try openRegistry(at: globalURL)
        let account: AccountRow = try registry.write { db in
            if let row = try AccountRow.load(db, accountID: accountID) { return row }
            let workspaceID = try makeWorkspaceID()
            guard ULID.isCanonical(workspaceID) else { throw LocalSetupError.invalidWorkspaceID }
            let created = nowMilliseconds()
            try db.execute(sql: "INSERT INTO local_accounts (workspace_id, workos_user_id, setup_state, created_at_ms, last_used_at_ms) VALUES (?, ?, 'pending_pin', ?, ?)", arguments: [workspaceID, accountID, created, created])
            return AccountRow(workspaceID: workspaceID, accountID: accountID, state: .pendingPIN, createdAtMilliseconds: created)
        }
        guard ULID.isCanonical(account.workspaceID) else { throw LocalSetupError.invalidWorkspaceID }
        let credential = try credentialStore.load(workspaceID: account.workspaceID)
        if let credential {
            guard credential.workspaceID == account.workspaceID, credential.isWellFormed else { throw LocalSetupError.invalidCredential }
            try prepareAndValidateWorkspace(account, allowCreation: false)
            if account.state == .pendingPIN {
                try registry.write { db in
                    try db.execute(sql: "UPDATE local_accounts SET setup_state = 'ready' WHERE workspace_id = ? AND setup_state = 'pending_pin'", arguments: [account.workspaceID])
                }
            }
            return .existingPINRequired(workspaceID: account.workspaceID)
        }
        guard account.state == .pendingPIN else { throw LocalSetupError.missingCredential }
        try prepareAndValidateWorkspace(account, allowCreation: true)
        return .needsPIN(workspaceID: account.workspaceID)
    }

    func createPIN(accountID: String, workspaceID: String, pin: String) throws {
        guard PINInput.isValid(pin) else { throw LocalSetupError.invalidPIN }
        guard ULID.isCanonical(workspaceID) else { throw LocalSetupError.invalidWorkspaceID }
        let registry = try openRegistry(at: rootURL.appendingPathComponent("global.sqlite"))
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
        try migrator.migrate(queue)
        try protectExistingFiles(in: rootURL)
        return queue
    }

    private func prepareAndValidateWorkspace(_ account: AccountRow, allowCreation: Bool) throws {
        let directory = rootURL.appendingPathComponent("Accounts", isDirectory: true).appendingPathComponent(account.workspaceID, isDirectory: true)
        let databaseURL = directory.appendingPathComponent("shell.sqlite")
        let files = FileManager.default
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
        let queue = try DatabaseQueue(path: databaseURL.path)
        if allowCreation {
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
            try migrator.migrate(queue)
        }
        let valid = try queue.read { db in
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workspace_metadata")
            guard count == 1, let row = try Row.fetchOne(db, sql: "SELECT singleton_id, workspace_id, workos_user_id, created_at_ms FROM workspace_metadata") else { return false }
            let singletonID: Int? = row["singleton_id"]
            let workspaceID: String? = row["workspace_id"]
            let accountID: String? = row["workos_user_id"]
            let createdAt: Int64? = row["created_at_ms"]
            return singletonID == 1 && workspaceID == account.workspaceID && accountID == account.accountID && createdAt == account.createdAtMilliseconds
        }
        guard valid else { throw LocalSetupError.damagedWorkspace }
        try protectExistingFiles(in: directory)
    }

    private func protectExistingFiles(in directory: URL) throws {
        let files = FileManager.default
        for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
        }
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

    static func load(_ db: Database, accountID: String) throws -> AccountRow? {
        guard let row = try Row.fetchOne(db, sql: "SELECT workspace_id, workos_user_id, setup_state, created_at_ms FROM local_accounts WHERE workos_user_id = ?", arguments: [accountID]) else { return nil }
        let workspaceID: String? = row["workspace_id"]
        let storedAccountID: String? = row["workos_user_id"]
        let rawState: String? = row["setup_state"]
        let createdAt: Int64? = row["created_at_ms"]
        guard let workspaceID, let storedAccountID, let rawState,
              let state = AccountSetupState(rawValue: rawState), let createdAt,
              storedAccountID == accountID else {
            throw LocalSetupError.damagedWorkspace
        }
        return AccountRow(workspaceID: workspaceID, accountID: storedAccountID, state: state, createdAtMilliseconds: createdAt)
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
