import Foundation
import Security
import Testing
import ModuleKit
import ModuleHost
@testable import TerminalModule
@testable import iossuperapp

/// The Terminal's token in the real Keychain, and its removal through the app's own registry entry. Simulator only: the
/// package's tests run on a Mac, whose Keychain is the user's.
@MainActor @Suite(.serialized) struct TerminalKeychainTests {
    private func store() throws -> KeychainTerminalTokenStore { KeychainTerminalTokenStore(workspaceID: try ULID.new()) }

    @Test func aTokenIsSavedReplacedAndRemovedForItsAccountOnly() throws {
        let mine = try store(), other = try store()
        defer { try? mine.delete(); try? other.delete() }
        #expect(try mine.load() == nil)
        try mine.save("first")
        try mine.save("second")
        try other.save("other")
        #expect(try mine.load() == "second")

        try mine.delete()
        try mine.delete()

        #expect(try mine.load() == nil)
        #expect(try other.load() == "other")
    }

    @Test func theTokenStaysOnThisUnlockedDevice() throws {
        let store = try store()
        defer { try? store.delete() }
        try store.save("secret")
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: KeychainTerminalTokenStore.service,
            kSecAttrAccount as String: store.workspaceID, kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        #expect((result as? [String: Any])?[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    /// The account erase's path: every registered module's cleanup, with nothing started.
    @Test(.timeLimit(.minutes(1))) func theAccountErasesCleanupRemovesTheToken() async throws {
        let store = try store()
        defer { try? store.delete() }
        try store.save("secret")
        let entry = try #require(AppModules.shippedEntries().first { $0.descriptor.id == TerminalModule.descriptor.id })
        let host = ModuleHost(registry: try ModuleRegistry([entry]))

        let problems = await host.cleanUpExternalData(for: AccountContext(workosUserID: "user_a", workspaceID: store.workspaceID))

        #expect(problems.isEmpty)
        #expect(try store.load() == nil)
    }
}
