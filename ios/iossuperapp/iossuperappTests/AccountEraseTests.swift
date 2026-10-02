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

    // MARK: Crash points of an erase (ISA-36 fault table, rows E0 to E8)
    //
    // Each test builds by hand what a kill at one step of `eraseAccount` leaves on disk, then relaunches with a fresh
    // service on the same root and the same PIN store (the Keychain outlives the process), and checks only what is on
    // disk, in the registry, and in the PIN store. The steps: (1) rename `Accounts/<id>` to `.erasing-<id>`, (2) delete the
    // registry rows, (3) remove the PIN verifier, (4) remove the marked folder.

    private func registry(_ root: URL) -> URL { root.appendingPathComponent("global.sqlite") }

    private func accountsFolder(_ root: URL) -> URL { root.appendingPathComponent("Accounts", isDirectory: true) }

    private func registryRows(_ root: URL, _ workspaceID: String) throws -> [String] {
        try SQL.strings(registry(root), "SELECT workos_user_id FROM local_accounts WHERE workspace_id = '\(workspaceID)'")
    }

    /// What step (1) does, with nothing after it.
    private func markErasing(_ root: URL, _ workspaceID: String) throws {
        let folder = WorkspaceLayout.directory(root: root, workspaceID: workspaceID)
        try FileManager.default.moveItem(at: folder, to: accountsFolder(root).appendingPathComponent(".erasing-\(workspaceID)"))
    }

    /// What step (2) does: the same two deletes in one transaction.
    private func deleteRegistryRows(_ root: URL, _ workspaceID: String) throws {
        try SQL.exec(registry(root), "BEGIN; DELETE FROM pin_retry_state WHERE workspace_id = '\(workspaceID)'; DELETE FROM local_accounts WHERE workspace_id = '\(workspaceID)'; COMMIT;")
    }

    /// E0. Kill before the rename: nothing changed, so the account is still whole after the relaunch.
    @Test(.timeLimit(.minutes(1))) func aKillBeforeTheRenameLeavesTheAccountWhole() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, credentials) = try await twoAccounts(root)

        let relaunched = LocalAccountSetupService(rootURL: root, credentialStore: credentials)

        #expect(try await relaunched.rememberedAccount(accountID: "user_one")?.workspaceID == Self.first)
        #expect(Set(try await relaunched.rememberedAccounts().map(\.workspaceID)) == [Self.first, Self.second])
        #expect(try credentials.load(workspaceID: Self.first) != nil)
        #expect(try registryRows(root, Self.first) == ["user_one"])
        let notes = WorkspaceLayout.directory(root: root, workspaceID: Self.first).appendingPathComponent("modules/dev.fixture/notes.txt")
        #expect(try String(contentsOf: notes, encoding: .utf8) == "data of user_one")
        try await relaunched.openWorkspace(accountID: "user_one", workspaceID: Self.first)
    }

    /// E2. Kill after the registry rows were deleted, before the PIN verifier went: the relaunch removes the PIN and the folder.
    @Test(.timeLimit(.minutes(1))) func aKillAfterTheRowsBeforeThePINIsFinishedOnTheNextLaunch() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, credentials) = try await twoAccounts(root)
        try markErasing(root, Self.first)
        try deleteRegistryRows(root, Self.first)

        let relaunched = LocalAccountSetupService(rootURL: root, credentialStore: credentials)

        #expect(try await relaunched.rememberedAccounts().map(\.workspaceID) == [Self.second])
        #expect(try credentials.load(workspaceID: Self.first) == nil)
        #expect(try registryRows(root, Self.first).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: accountsFolder(root).path) == [Self.second])
        #expect(try credentials.load(workspaceID: Self.second) != nil, "The other account keeps its PIN")
        try await relaunched.openWorkspace(accountID: "user_two", workspaceID: Self.second)
    }

    /// E3. Kill after the PIN verifier went, before the marked folder was removed: the relaunch removes the folder.
    @Test(.timeLimit(.minutes(1))) func aKillAfterThePINBeforeTheFolderIsFinishedOnTheNextLaunch() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, credentials) = try await twoAccounts(root)
        try markErasing(root, Self.first)
        try deleteRegistryRows(root, Self.first)
        try credentials.remove(workspaceID: Self.first)

        let relaunched = LocalAccountSetupService(rootURL: root, credentialStore: credentials)

        #expect(try await relaunched.rememberedAccount(accountID: "user_one") == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: accountsFolder(root).path) == [Self.second])
        #expect(try registryRows(root, Self.first).isEmpty)
        #expect(try await relaunched.rememberedAccounts().map(\.workspaceID) == [Self.second])
    }

    /// E7. Only a canonical ULID after `.erasing-` names an erase. Anything else, a lowercase ULID included, is left alone,
    /// and the account it seems to name stays whole.
    @Test(.timeLimit(.minutes(1))) func aStrayErasingFolderWithoutACanonicalIDIsIgnoredAndLeftAlone() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, credentials) = try await twoAccounts(root)
        let strays = [".erasing-notaulid", ".erasing-\(Self.first.lowercased())"]
        for name in strays {
            let stray = accountsFolder(root).appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
            try Data("stray".utf8).write(to: stray.appendingPathComponent("keep.txt"))
        }

        let relaunched = LocalAccountSetupService(rootURL: root, credentialStore: credentials)

        #expect(Set(try await relaunched.rememberedAccounts().map(\.workspaceID)) == [Self.first, Self.second])
        #expect(try await relaunched.prepare(accountID: "user_one") == .existingPINRequired(workspaceID: Self.first))
        #expect(try credentials.load(workspaceID: Self.first) != nil)
        #expect(try registryRows(root, Self.first) == ["user_one"])
        for name in strays {
            #expect(FileManager.default.fileExists(atPath: accountsFolder(root).appendingPathComponent("\(name)/keep.txt").path), "\(name) is left as it was")
        }
        try await relaunched.openWorkspace(accountID: "user_one", workspaceID: Self.first)
    }

    /// E8. Characterization of today's behavior (ISA-36 design note, accidental difference 4): with an `.erasing-` leftover
    /// and no registry, the sweep returns early and `prepare` reports the workspace damaged because `Accounts/` isn't
    /// empty. The leftover and the PIN stay. Only reachable after the registry itself was lost.
    @Test(.timeLimit(.minutes(1))) func anErasingLeftoverWithNoRegistryIsReportedDamagedAndKept() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = MemoryPINCredentials()
        let setUp = LocalAccountSetupService(rootURL: root, credentialStore: credentials, makeWorkspaceID: { Self.first })
        _ = try await setUp.prepare(accountID: "user_one")
        try await setUp.createPIN(accountID: "user_one", workspaceID: Self.first, pin: "004286")
        try markErasing(root, Self.first)
        try FileManager.default.removeItem(at: registry(root))

        let relaunched = LocalAccountSetupService(rootURL: root, credentialStore: credentials)

        #expect(try await relaunched.rememberedAccounts().isEmpty)
        #expect(try await relaunched.rememberedAccount(accountID: "user_one") == nil)
        await #expect(throws: LocalSetupError.damagedWorkspace) { try await relaunched.prepare(accountID: "user_one") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: accountsFolder(root).path) == [".erasing-\(Self.first)"])
        #expect(FileManager.default.fileExists(atPath: accountsFolder(root).appendingPathComponent(".erasing-\(Self.first)/shell.sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: registry(root).path), "No registry is made up over the leftover")
        #expect(try credentials.load(workspaceID: Self.first) != nil)
    }

    @Test func anotherUserCannotEraseAnAccount() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, _) = try await twoAccounts(root)

        await #expect(throws: LocalSetupError.self) { try await service.eraseAccount(accountID: "user_two", workspaceID: Self.first) }
        #expect(FileManager.default.fileExists(atPath: WorkspaceLayout.directory(root: root, workspaceID: Self.first).path))
    }
}
