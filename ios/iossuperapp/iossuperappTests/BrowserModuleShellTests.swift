import Foundation
import Testing
import WebKit
import ModuleKit
import ModuleHost
@testable import BrowserModule
@testable import iossuperapp

/// The Browser on the real shell: the app's own registry entry, a real `ModuleHost`, the real `ShellModuleWorkspace`, and
/// real WebKit stores (ISA-74). Simulator only.
@MainActor @Suite(.serialized) struct BrowserModuleShellTests {
    let id = BrowserModule.descriptor.id

    private func host() throws -> ModuleHost {
        let entry = try #require(AppModules.shippedEntries().first { $0.descriptor.id == BrowserModule.descriptor.id })
        return ModuleHost(registry: try ModuleRegistry([entry]))
    }

    private func workspace(_ root: URL, accountID: String, workspaceID: String) async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
        _ = try await service.prepare(accountID: accountID)
        try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID)
    }

    private func waitForReady(_ host: ModuleHost) async -> Bool {
        for _ in 0..<3_000 {
            if host.health(id) == .ready { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return host.health(id) == .ready
    }

    /// Makes the account's store with a cookie in it, as browsing would, and lets go of it.
    private func makeStore(for workspaceID: String) async throws -> UUID {
        let storeID = try BrowserStoreID.uuid(forWorkspaceID: workspaceID)
        let store = WKWebsiteDataStore(forIdentifier: storeID)
        let cookie = try #require(HTTPCookie(properties: [.name: "isa74", .value: "shell", .domain: "example.test", .path: "/", .expires: Date().addingTimeInterval(3_600)]))
        await store.httpCookieStore.setCookie(cookie)
        return storeID
    }

    /// Through the Browser's own directory, which starts WebKit first (see `BrowserWebKitStoreTests.identifiers()`).
    private func identifiers() async -> Set<UUID> { await WebKitBrowserStores().identifiers() }

    @Test(.timeLimit(.minutes(1))) func clearDataRemovesTheAccountsStoreAndRestartsTheBrowser() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa74-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceID = try ULID.new()
        let account = try await workspace(root, accountID: "user_a", workspaceID: workspaceID)
        let host = try host()
        await host.start(in: account)
        #expect(await waitForReady(host))
        let storeID = try await makeStore(for: workspaceID)
        #expect(await identifiers().contains(storeID))

        try await host.clearData(for: id)

        #expect(await !identifiers().contains(storeID))
        #expect(await waitForReady(host), "The Browser runs again after Clear Data")
        await host.stopAll()
    }

    /// The erase runs every cleanup for one account: its store goes, another account's stays.
    @Test(.timeLimit(.minutes(1))) func erasingAnAccountRemovesItsStoreOnly() async throws {
        let workspaceA = try ULID.new()
        let workspaceB = try ULID.new()
        let storeA = try await makeStore(for: workspaceA)
        let storeB = try await makeStore(for: workspaceB)
        let host = try host()

        let problems = await host.cleanUpExternalData(for: AccountContext(workosUserID: "user_a", workspaceID: workspaceA))

        #expect(problems.isEmpty)
        let left = await identifiers()
        #expect(!left.contains(storeA))
        #expect(left.contains(storeB), "Another account's store is never touched")
        _ = await host.cleanUpExternalData(for: AccountContext(workosUserID: "user_b", workspaceID: workspaceB))
        #expect(await !identifiers().contains(storeB))
    }
}
