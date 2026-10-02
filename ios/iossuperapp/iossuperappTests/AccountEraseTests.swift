import Foundation
import Testing
@testable import iossuperapp

/// Erasing one account on real files: only that account's workspace, PIN, retry state, and registry row go.
struct AccountEraseTests {
    static let first = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let second = "01BX5ZZKBKACTAV9WEVGEMMVRZ"

    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa31-\(UUID().uuidString)", isDirectory: true) }

    /// Two ready accounts with the same module folder name, sharing one PIN store as the Keychain is shared.
    private func twoAccounts(_ root: URL) async throws -> (LocalAccountSetupService, MemoryPINCredentials) {
        let credentials = MemoryPINCredentials()
        let ids = [Self.first, Self.second]
        for (index, accountID) in ["user_one", "user_two"].enumerated() {
            let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, makeWorkspaceID: { ids[index] })
            _ = try await service.prepare(accountID: accountID)
            try await service.createPIN(accountID: accountID, workspaceID: ids[index], pin: "004286")
            let modules = WorkspaceLayout.directory(root: root, workspaceID: ids[index]).appendingPathComponent("modules/dev.fixture", isDirectory: true)
            try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
            try Data("data of \(accountID)".utf8).write(to: modules.appendingPathComponent("notes.txt"))
        }
        return (LocalAccountSetupService(rootURL: root, credentialStore: credentials), credentials)
    }

    @Test func erasingOneAccountLeavesTheOtherWhole() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, credentials) = try await twoAccounts(root)

        try await service.eraseAccount(accountID: "user_one", workspaceID: Self.first)

        #expect(!FileManager.default.fileExists(atPath: WorkspaceLayout.directory(root: root, workspaceID: Self.first).path))
        #expect(try credentials.load(workspaceID: Self.first) == nil)
        #expect(try await service.rememberedAccount(accountID: "user_one") == nil)
        let kept = WorkspaceLayout.directory(root: root, workspaceID: Self.second).appendingPathComponent("modules/dev.fixture/notes.txt")
        #expect(try String(contentsOf: kept, encoding: .utf8) == "data of user_two")
        #expect(try credentials.load(workspaceID: Self.second) != nil)
        #expect(try await service.rememberedAccounts().map(\.workspaceID) == [Self.second])
        try await service.openWorkspace(accountID: "user_two", workspaceID: Self.second)
    }

    @Test func signingInAgainAfterAnEraseStartsAFreshAccount() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, _) = try await twoAccounts(root)
        try await service.eraseAccount(accountID: "user_one", workspaceID: Self.first)

        let status = try await service.prepare(accountID: "user_one")

        guard case .needsPIN(let workspaceID) = status else { Issue.record("Expected a new PIN, got \(status)"); return }
        #expect(workspaceID != Self.first)
    }

    /// A crash right after the folder was renamed leaves the registry row and PIN behind; the next launch finishes the erase
    /// instead of reporting the account's workspace as damaged.
    @Test func anEraseACrashInterruptedIsFinishedOnTheNextLaunch() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, credentials) = try await twoAccounts(root)
        let folder = WorkspaceLayout.directory(root: root, workspaceID: Self.first)
        try FileManager.default.moveItem(at: folder, to: folder.deletingLastPathComponent().appendingPathComponent(".erasing-\(Self.first)"))

        #expect(try await service.rememberedAccount(accountID: "user_one") == nil)

        #expect(try credentials.load(workspaceID: Self.first) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path) == [Self.second])
        #expect(try await service.rememberedAccounts().map(\.workspaceID) == [Self.second])
    }

    /// From the ISA-31 review: one leftover that couldn't be finished blocked sign-in for every account.
    @Test func aLeftoverThatCannotBeFinishedNeverBlocksAnotherAccount() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, credentials) = try await twoAccounts(root)
        credentials.failRemoving = [Self.first]
        let folder = WorkspaceLayout.directory(root: root, workspaceID: Self.first)
        try FileManager.default.moveItem(at: folder, to: folder.deletingLastPathComponent().appendingPathComponent(".erasing-\(Self.first)"))

        #expect(try await service.rememberedAccount(accountID: "user_two")?.workspaceID == Self.second)
        #expect(try await service.rememberedAccounts().map(\.workspaceID) == [Self.second])

        credentials.failRemoving = []
        _ = try await service.rememberedAccounts()
        #expect(try credentials.load(workspaceID: Self.first) == nil, "Finished once it can be")
    }

    @Test func anotherUserCannotEraseAnAccount() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, _) = try await twoAccounts(root)

        await #expect(throws: LocalSetupError.self) { try await service.eraseAccount(accountID: "user_two", workspaceID: Self.first) }
        #expect(FileManager.default.fileExists(atPath: WorkspaceLayout.directory(root: root, workspaceID: Self.first).path))
    }
}
