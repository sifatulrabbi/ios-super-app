import Foundation
import ModuleKit
import SQLite3
import Testing
@testable import iossuperapp

struct LocalAccountSetupTests {
    @Test func firstValidatedAccountGetsOneStablePendingWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryPINCredentials()
        let service = LocalAccountSetupService(
            rootURL: root,
            credentialStore: credentials,
            makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" },
            nowMilliseconds: { 1_800_000_000_000 }
        )

        let first = try await service.prepare(accountID: "user_server")
        let retry = try await service.prepare(accountID: "user_server")

        #expect(first == .needsPIN(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        #expect(retry == first)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("global.sqlite").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Accounts/01ARZ3NDEKTSV4RRFFQ69G5FAV/shell.sqlite").path))
    }

    @Test func confirmedPINCreatesOneVerifierAndRestoreDoesNotUnlock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryPINCredentials()
        let service = LocalAccountSetupService(
            rootURL: root,
            credentialStore: credentials,
            makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" },
            nowMilliseconds: { 1_800_000_000_000 }
        )

        let prepared = try await service.prepare(accountID: "user_server")
        #expect(prepared == .needsPIN(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        try await service.createPIN(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", pin: "004286")

        let restored = LocalAccountSetupService(rootURL: root, credentialStore: credentials)
        #expect(try await restored.prepare(accountID: "user_server") == .existingPINRequired(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        #expect(try credentials.load(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV") != nil)
    }

    @Test func establishedWorkspaceIsNeverRecreatedIfDatabaseDisappears() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryPINCredentials()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
        _ = try await service.prepare(accountID: "user_server")
        try await service.createPIN(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", pin: "004286")
        let database = root.appendingPathComponent("Accounts/01ARZ3NDEKTSV4RRFFQ69G5FAV/shell.sqlite")
        try FileManager.default.removeItem(at: database)

        await #expect(throws: LocalSetupError.damagedWorkspace) {
            try await service.prepare(accountID: "user_server")
        }
        #expect(!FileManager.default.fileExists(atPath: database.path))
    }

    @Test func pendingWorkspaceWithUnknownFilesIsNotRebuilt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
        _ = try await service.prepare(accountID: "user_server")
        let directory = root.appendingPathComponent("Accounts/01ARZ3NDEKTSV4RRFFQ69G5FAV")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("shell.sqlite"))
        try Data("keep".utf8).write(to: directory.appendingPathComponent("unexpected.txt"))

        await #expect(throws: LocalSetupError.damagedWorkspace) {
            try await service.prepare(accountID: "user_server")
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("shell.sqlite").path))
    }

    @Test func entireStoreIsExcludedFromBackupAndProtected() async throws {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("isa15-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
        _ = try await service.prepare(accountID: "user_server")

        #expect(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        for path in [root, root.appendingPathComponent("global.sqlite"), root.appendingPathComponent("Accounts"), root.appendingPathComponent("Accounts/01ARZ3NDEKTSV4RRFFQ69G5FAV"), root.appendingPathComponent("Accounts/01ARZ3NDEKTSV4RRFFQ69G5FAV/shell.sqlite")] {
            let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
            #if targetEnvironment(simulator)
            // The simulator accepts Data Protection attributes but does not report them back on its host filesystem.
            if let reported = attributes[.protectionKey] as? String {
                #expect(reported == FileProtectionType.complete.rawValue)
            }
            #else
            #expect(attributes[.protectionKey] as? String == FileProtectionType.complete.rawValue)
            #endif
        }
    }

    @Test func interruptedAfterCredentialWriteRecoversReadyButNeverUnlocks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryPINCredentials()
        credentials.throwAfterAdd = true
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
        _ = try await service.prepare(accountID: "user_server")
        await #expect(throws: LocalSetupError.invalidCredential) {
            try await service.createPIN(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", pin: "004286")
        }

        let restarted = LocalAccountSetupService(rootURL: root, credentialStore: credentials)
        #expect(try await restarted.prepare(accountID: "user_server") == .existingPINRequired(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        await #expect(throws: LocalSetupError.damagedWorkspace) {
            try await restarted.createPIN(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", pin: "123456")
        }
    }

    @Test func invalidGeneratedULIDCannotBecomeAPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { "8BAD/ID" })
        await #expect(throws: LocalSetupError.invalidWorkspaceID) {
            try await service.prepare(accountID: "user_server")
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Accounts/8BAD/ID").path))
        #expect(!ULID.isCanonical("8ZZZZZZZZZZZZZZZZZZZZZZZZZ"))
        #expect(!ULID.isCanonical("01arz3ndektsv4rrffq69g5fav"))
    }

    @Test func rawPINAndSessionSentinelNeverEnterWorkspaceFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
        _ = try await service.prepare(accountID: "user_server")
        try await service.createPIN(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", pin: "004286")
        let files = [root.appendingPathComponent("global.sqlite"), root.appendingPathComponent("Accounts/01ARZ3NDEKTSV4RRFFQ69G5FAV/shell.sqlite")]
        for file in files {
            let data = try Data(contentsOf: file)
            #expect(data.range(of: Data("004286".utf8)) == nil)
            #expect(data.range(of: Data("sentinel-access-token".utf8)) == nil)
        }
    }

    @Test func differentWorkOSAccountsKeepDifferentWorkspacesAndPINRecords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryPINCredentials()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials)
        guard case let .needsPIN(firstID) = try await service.prepare(accountID: "user_one"),
              case let .needsPIN(secondID) = try await service.prepare(accountID: "user_two") else {
            Issue.record("Both validated users should need their own first PIN")
            return
        }
        #expect(firstID != secondID)
        try await service.createPIN(accountID: "user_one", workspaceID: firstID, pin: "004286")
        #expect(try await service.prepare(accountID: "user_one") == .existingPINRequired(workspaceID: firstID))
        #expect(try await service.prepare(accountID: "user_two") == .needsPIN(workspaceID: secondID))
        #expect(try credentials.load(workspaceID: firstID) != nil)
        #expect(try credentials.load(workspaceID: secondID) == nil)
    }

    @Test func missingOrMismatchedShellIdentityFailsClosed() async throws {
        for mutation in ["DELETE FROM workspace_metadata", "UPDATE workspace_metadata SET workos_user_id = 'another_user'"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
            _ = try await service.prepare(accountID: "user_server")
            let database = root.appendingPathComponent("Accounts/01ARZ3NDEKTSV4RRFFQ69G5FAV/shell.sqlite")
            var connection: OpaquePointer?
            #expect(sqlite3_open(database.path, &connection) == SQLITE_OK)
            #expect(sqlite3_exec(connection, mutation, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(connection)

            await #expect(throws: LocalSetupError.damagedWorkspace) {
                try await service.prepare(accountID: "user_server")
            }
        }
    }

    // ISA-38: each successful bootstrap saves the email the server confirmed; one without an email keeps the saved one.
    @Test func prepareSavesTheServerEmailAndLaterBootstrapsUpdateIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa38-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryPINCredentials()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
        _ = try await service.prepare(accountID: "user_server", email: "first@example.com")
        try await service.createPIN(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", pin: "004286")
        #expect(try await service.rememberedAccounts().map(\.email) == ["first@example.com"])
        #expect(try await service.rememberedAccount(accountID: "user_server")?.email == "first@example.com")

        _ = try await service.prepare(accountID: "user_server", email: "changed@example.com")
        #expect(try await service.rememberedAccounts().map(\.label) == ["changed@example.com"])

        _ = try await service.prepare(accountID: "user_server", email: nil)
        #expect(try await service.rememberedAccounts().map(\.email) == ["changed@example.com"], "A failed server lookup keeps the saved email")
        #expect(await service.savedEmail(accountID: "user_server") == "changed@example.com")
        #expect(await service.savedEmail(accountID: "user_unknown") == nil)
    }

    // ISA-42: the session check fills in the email through saveEmail, which only updates a row that already exists.
    @Test(.timeLimit(.minutes(1))) func saveEmailUpdatesAnExistingAccountAndKeepsTheSavedOneForABlankEmail() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa42-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
        _ = try await service.prepare(accountID: "user_server", email: nil)
        try await service.createPIN(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", pin: "004286")

        try await service.saveEmail(accountID: "user_server", email: "  Saved@Example.com ")
        #expect(await service.savedEmail(accountID: "user_server") == AccountDisplay.normalizedEmail("  Saved@Example.com "))
        #expect(try await service.rememberedAccounts().map(\.accountID) == ["user_server"])

        try await service.saveEmail(accountID: "user_server", email: "   ")
        #expect(await service.savedEmail(accountID: "user_server") == AccountDisplay.normalizedEmail("Saved@Example.com"))
    }

    // Unlike prepare, it never creates an account: a check that lands after the account was erased must not bring its row back.
    @Test(.timeLimit(.minutes(1))) func saveEmailForAnAccountThatIsNotThereCreatesNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa42-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })

        // No registry yet: nothing is created on disk.
        try await service.saveEmail(accountID: "user_gone", email: "gone@example.com")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("global.sqlite").path))

        // A registry with another account: no row is added for this one.
        _ = try await service.prepare(accountID: "user_server", email: nil)
        try await service.createPIN(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", pin: "004286")
        try await service.saveEmail(accountID: "user_gone", email: "gone@example.com")
        #expect(await service.savedEmail(accountID: "user_gone") == nil)
        #expect(await service.savedEmail(accountID: "user_server") == nil)

        // An erased account stays erased.
        try await service.eraseAccount(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        try await service.saveEmail(accountID: "user_server", email: "back@example.com")
        #expect(await service.savedEmail(accountID: "user_server") == nil)
        #expect(try await service.rememberedAccounts().isEmpty)
    }

    @Test func registryFromBeforeTheEmailColumnMigratesWithNoEmailAndTheFallbackLabel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa38-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryPINCredentials()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
        _ = try await service.prepare(accountID: "user_server")
        try await service.createPIN(accountID: "user_server", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", pin: "004286")
        // Put the registry back to how a build before registry-v4 left it.
        var connection: OpaquePointer?
        #expect(sqlite3_open(root.appendingPathComponent("global.sqlite").path, &connection) == SQLITE_OK)
        #expect(sqlite3_exec(connection, "ALTER TABLE local_accounts DROP COLUMN email; DELETE FROM grdb_migrations WHERE identifier = 'registry-v4-account-email'", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(connection)

        let upgraded = LocalAccountSetupService(rootURL: root, credentialStore: credentials)
        let accounts = try await upgraded.rememberedAccounts()

        #expect(accounts.map(\.email) == [nil])
        #expect(accounts.map(\.label) == ["Account ending rver"])
        _ = try await upgraded.prepare(accountID: "user_server", email: "late@example.com")
        #expect(try await upgraded.rememberedAccounts().map(\.label) == ["late@example.com"])
    }

    @Test func malformedPersistedWorkspaceIDNeverBecomesAPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { "01ARZ3NDEKTSV4RRFFQ69G5FAV" })
        _ = try await service.prepare(accountID: "user_server")
        var connection: OpaquePointer?
        #expect(sqlite3_open(root.appendingPathComponent("global.sqlite").path, &connection) == SQLITE_OK)
        #expect(sqlite3_exec(connection, "UPDATE local_accounts SET workspace_id = '../other'", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(connection)

        await #expect(throws: LocalSetupError.invalidWorkspaceID) {
            try await service.prepare(accountID: "user_server")
        }
    }
}

final class MemoryPINCredentials: PINCredentialStoring, @unchecked Sendable {
    private var values: [String: PINCredential] = [:]
    var throwAfterAdd = false
    /// Workspaces whose verifier can't be removed, like a Keychain error.
    var failRemoving: Set<String> = []

    func load(workspaceID: String) throws -> PINCredential? { values[workspaceID] }

    func add(_ credential: PINCredential) throws {
        guard values[credential.workspaceID] == nil else { throw LocalSetupError.credentialAlreadyExists }
        values[credential.workspaceID] = credential
        if throwAfterAdd { throw LocalSetupError.invalidCredential }
    }

    func replace(_ credential: PINCredential) throws { values[credential.workspaceID] = credential }

    func remove(workspaceID: String) throws {
        if failRemoving.contains(workspaceID) { throw LocalSetupError.invalidCredential }
        values[workspaceID] = nil
    }
}
