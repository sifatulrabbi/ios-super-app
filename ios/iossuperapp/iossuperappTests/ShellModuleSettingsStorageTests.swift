import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// Module settings live in the account's `shell.sqlite`, one row per module.
struct ShellModuleSettingsStorageTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let otherWorkspaceID = "01BX5ZZKBKACTAV9WEVGEMMVRZ"

    private func readyWorkspace(root: URL, accountID: String = "user_server", workspaceID: String = workspaceID) async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID }, nowMilliseconds: { 1_800_000_000_000 })
        _ = try await service.prepare(accountID: accountID)
        try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID, nowMilliseconds: { 1_900_000_000_000 })
    }

    private func newRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("isa18-\(UUID().uuidString)", isDirectory: true)
    }

    private static let fixture = ModuleDescriptor(id: ModuleID("dev.fixture"), displayName: "Fixture", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)

    /// The migration write: it lands only while the row still holds what the migration read, so it never clobbers a
    /// save that happened in between.
    @Test func aGuardedSaveReplacesOnlyTheRowItExpects() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try await readyWorkspace(root: root).settingsStorage(for: Self.fixture)
        let old = StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":4}"#.utf8))
        let migrated = StoredModuleSettings(schemaVersion: 2, payload: Data(#"{"stride":4}"#.utf8))
        let userChoice = StoredModuleSettings(schemaVersion: 2, payload: Data(#"{"stride":9}"#.utf8))

        #expect(try await storage.save(migrated, replacing: old) == false)
        #expect(try await storage.load() == nil)

        try await storage.save(old)
        try await storage.save(userChoice)
        #expect(try await storage.save(migrated, replacing: old) == false)
        #expect(try await storage.load() == userChoice)

        try await storage.save(old)
        #expect(try await storage.save(migrated, replacing: old))
        #expect(try await storage.load() == migrated)

        // Rows a module or an older build wrote by hand: unsorted keys, pretty-printed, non-ASCII. The guard compares the
        // exact text `load` returned, so each still matches itself and only itself.
        for payload in [#"{"stride":4,"label":"a"}"#, "{\n  \"label\" : \"b\",\n  \"stride\" : 4\n}", #"{"label":"café ☕︎ 日本","stride":4}"#] {
            let handWritten = StoredModuleSettings(schemaVersion: 1, payload: Data(payload.utf8))
            try await storage.save(handWritten)
            let read = try #require(try await storage.load())
            #expect(read == handWritten)
            #expect(try await storage.save(migrated, replacing: StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"label":"a","stride":4}"#.utf8))) == false)
            #expect(try await storage.save(migrated, replacing: read))
            #expect(try await storage.load() == migrated)
        }
    }

    @Test func savesSettingsInTheShellDatabaseAndReadsThemBack() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let storage = workspace.settingsStorage(for: Self.fixture)
        #expect(try await storage.load() == nil)

        try await storage.save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":10}"#.utf8)))
        try await storage.save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":5}"#.utf8)))

        #expect(try await workspace.settingsStorage(for: Self.fixture).load() == StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":5}"#.utf8)))
        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")
        #expect(try SQL.strings(database, "SELECT module_id || '|' || schema_version || '|' || payload_json || '|' || updated_at_ms FROM module_settings") == [#"dev.fixture|1|{"step":5}|1900000000000"#])
    }

    @Test func twoAccountsWithTheSameModuleKeepSeparateSettings() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await readyWorkspace(root: root)
        let second = try await readyWorkspace(root: root, accountID: "user_other", workspaceID: Self.otherWorkspaceID)

        try await first.settingsStorage(for: Self.fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":10}"#.utf8)))

        #expect(try await second.settingsStorage(for: Self.fixture).load() == nil)
    }

    @Test func neverCreatesAMissingShellDatabase() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")
        try FileManager.default.removeItem(at: database)

        await #expect(throws: (any Error).self) { try await workspace.settingsStorage(for: Self.fixture).load() }
        await #expect(throws: (any Error).self) { try await workspace.settingsStorage(for: Self.fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data("{}".utf8))) }
        #expect(!FileManager.default.fileExists(atPath: database.path))
    }
}
