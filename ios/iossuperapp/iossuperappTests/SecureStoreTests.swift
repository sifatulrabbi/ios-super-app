import Foundation
import Security
import Testing
@testable import iossuperapp

@MainActor struct SecureStoreTests {
    @Test func emptySessionIsSignedOut() async throws {
        let account = "test-session-\(try ULID.new())"
        defer { deleteTestItem(account) }
        let store = KeychainSessionStore(account: account)
        let tokens = try await store.load()
        #expect(tokens == nil)
    }

    @Test func installationIDIsStableAndCanonical() async throws {
        let account = "test-installation-\(try ULID.new())"
        defer { deleteTestItem(account) }
        let store = KeychainInstallationStore(account: account)
        let first = try await store.installationID()
        let second = try await store.installationID()
        #expect(first == second)
        #expect(first.count == 26)
        #expect(first.range(of: "^[0-7][0-9A-HJKMNP-TV-Z]{25}$", options: .regularExpression) != nil)
    }

    private func deleteTestItem(_ account: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.sifatulrabbi.iossuperapp", kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
    }
}
