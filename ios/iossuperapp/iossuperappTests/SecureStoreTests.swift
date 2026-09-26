import Foundation
import Testing
@testable import iossuperapp

@MainActor struct SecureStoreTests {
    @Test func emptySessionIsSignedOut() async throws {
        let store = KeychainSessionStore()
        let tokens = try await store.load()
        #expect(tokens == nil)
    }

    @Test func installationIDIsStableAndCanonical() async throws {
        let store = KeychainInstallationStore()
        let first = try await store.installationID()
        let second = try await store.installationID()
        #expect(first == second)
        #expect(first.count == 26)
        #expect(first.range(of: "^[0-7][0-9A-HJKMNP-TV-Z]{25}$", options: .regularExpression) != nil)
    }
}
