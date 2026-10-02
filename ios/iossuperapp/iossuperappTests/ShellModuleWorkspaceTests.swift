import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

struct ShellModuleWorkspaceTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let otherWorkspaceID = "01BX5ZZKBKACTAV9WEVGEMMVRZ"

    private static func descriptor(_ id: String, enabledByDefault: Bool = true, storage: Int = 1) -> ModuleDescriptor {
        ModuleDescriptor(id: ModuleID(id), displayName: id, systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: storage, settingsSchemaVersion: 1, enabledByDefault: enabledByDefault)
    }

    /// A real ready workspace on disk, made by the same service the app uses.
    private func readyWorkspace(root: URL, accountID: String = "user_server", workspaceID: String = workspaceID) async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
        _ = try await service.prepare(accountID: accountID)
        try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID)
    }

    private func newRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("isa17-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func aSavedChoiceOverridesTheDefaultAndStaysPerAccount() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await readyWorkspace(root: root)
        let second = try await readyWorkspace(root: root, accountID: "user_other", workspaceID: Self.otherWorkspaceID)
        let on = Self.descriptor("dev.on"), off = Self.descriptor("dev.off", enabledByDefault: false)

        try await first.setEnabled(false, for: on.id)
        try await first.setEnabled(true, for: off.id)
        try await first.setEnabled(true, for: off.id)

        #expect(try await first.enabledModules(among: [on, off]) == [off.id])
        #expect(try await second.enabledModules(among: [on, off]) == [on.id], "The other account keeps the defaults")
        let reopened = ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID)
        #expect(try await reopened.enabledModules(among: [on, off]) == [off.id], "The choice is saved, not held in memory")
    }

    @Test func savingAChoiceNeverCreatesAMissingShellDatabase() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")
        try FileManager.default.removeItem(at: database)

        await #expect(throws: (any Error).self) { try await workspace.setEnabled(true, for: ModuleID("dev.on")) }
        #expect(!FileManager.default.fileExists(atPath: database.path))
    }

    @Test func modulesFollowTheirDefaultUntilTheAccountSavesAChoice() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let on = Self.descriptor("dev.on"), off = Self.descriptor("dev.off", enabledByDefault: false)
        #expect(try await workspace.enabledModules(among: [on, off]) == [on.id])

        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")
        try SQL.exec(database, """
            INSERT INTO module_state (module_id, enabled, updated_at_ms) VALUES ('dev.on', 0, 1), ('dev.off', 1, 1), ('dev.gone', 1, 1);
            """)
        #expect(try await workspace.enabledModules(among: [on, off]) == [off.id])
    }

    @Test func readingStateNeverCreatesAMissingShellDatabase() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let database = root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite")
        try FileManager.default.removeItem(at: database)

        await #expect(throws: (any Error).self) { try await workspace.enabledModules(among: [Self.descriptor("dev.on")]) }
        #expect(!FileManager.default.fileExists(atPath: database.path))
    }

    @Test func storageRootIsTheModulesCurrentSchemaFolderInsideTheWorkspace() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)

        let url = try await workspace.storageRoot(for: Self.descriptor("dev.fixture", storage: 3))

        #expect(url.standardizedFileURL == root.appendingPathComponent("Accounts/\(Self.workspaceID)/modules/dev.fixture/data-v3", isDirectory: true).standardizedFileURL)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    @Test func anotherSchemaFolderStopsStartupWithoutDeletingAnything() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let moduleFolder = root.appendingPathComponent("Accounts/\(Self.workspaceID)/modules/dev.fixture", isDirectory: true)
        let newer = moduleFolder.appendingPathComponent("data-v2", isDirectory: true)
        try FileManager.default.createDirectory(at: newer, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: newer.appendingPathComponent("notes.json"))

        await #expect(throws: ModuleFailure(.storageUnavailable)) {
            try await workspace.storageRoot(for: Self.descriptor("dev.fixture", storage: 1))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: moduleFolder.path) == ["data-v2"])
        #expect(try Data(contentsOf: newer.appendingPathComponent("notes.json")) == Data("keep".utf8))
    }

    /// Found in the PR #13 review: a second schema folder was only noticed when the current one was missing.
    @Test func anotherSchemaFolderBesideTheCurrentOneStillStopsStartup() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let moduleFolder = root.appendingPathComponent("Accounts/\(Self.workspaceID)/modules/dev.fixture", isDirectory: true)
        for folder in ["data-v1", "data-v2"] {
            try FileManager.default.createDirectory(at: moduleFolder.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
        }

        await #expect(throws: ModuleFailure(.storageUnavailable)) {
            try await workspace.storageRoot(for: Self.descriptor("dev.fixture", storage: 1))
        }
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: moduleFolder.path)) == ["data-v1", "data-v2"])
    }

    /// Found in the second review of PR #13: `data-v01` parsed as version 1 and was taken for the current folder.
    @Test func aZeroPaddedSchemaFolderCountsAsAnotherFolder() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let moduleFolder = root.appendingPathComponent("Accounts/\(Self.workspaceID)/modules/dev.fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: moduleFolder.appendingPathComponent("data-v01", isDirectory: true), withIntermediateDirectories: true)

        await #expect(throws: ModuleFailure(.storageUnavailable)) {
            try await workspace.storageRoot(for: Self.descriptor("dev.fixture", storage: 1))
        }
    }

    @Test func namesThatOnlyLookLikeSchemaFoldersAreIgnored() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)
        let moduleFolder = root.appendingPathComponent("Accounts/\(Self.workspaceID)/modules/dev.fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: moduleFolder.appendingPathComponent("data-v1.tmp", isDirectory: true), withIntermediateDirectories: true)

        let url = try await workspace.storageRoot(for: Self.descriptor("dev.fixture", storage: 1))
        #expect(url.lastPathComponent == "data-v1")
    }

    @Test func twoAccountsWithTheSameModuleGetSeparateRoots() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await readyWorkspace(root: root)
        let second = try await readyWorkspace(root: root, accountID: "user_other", workspaceID: Self.otherWorkspaceID)
        let fixture = Self.descriptor("dev.fixture")

        let firstRoot = try await first.storageRoot(for: fixture)
        let secondRoot = try await second.storageRoot(for: fixture)

        #expect(firstRoot != secondRoot)
        #expect(firstRoot.path.contains(Self.workspaceID))
        #expect(secondRoot.path.contains(Self.otherWorkspaceID))
        #expect(second.account == AccountContext(workosUserID: "user_other", workspaceID: Self.otherWorkspaceID))
    }

    @Test func anInvalidModuleIDNeverBecomesAPath() async throws {
        let root = newRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await readyWorkspace(root: root)

        await #expect(throws: ModuleFailure(.storageUnavailable)) {
            try await workspace.storageRoot(for: Self.descriptor("../escape"))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Accounts/\(Self.workspaceID)/escape").path))
    }
}
