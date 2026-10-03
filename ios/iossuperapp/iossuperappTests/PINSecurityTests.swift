import Foundation
import ModuleKit
import Security
import Testing
@testable import iossuperapp

struct PINSecurityTests {
    @Test func knownPBKDF2VectorPreservesLeadingZeroPIN() throws {
        let hex = "2a5be99b16ea66fbc0121f036dec12c9ab8ebf00c60933278f424bdcd27042de"
        let expected = Data((0..<32).map { UInt8(hex.dropFirst($0 * 2).prefix(2), radix: 16)! })
        let credential = PINCredential(
            version: 1, workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
            salt: Data(repeating: 0, count: 32), rounds: 600_000,
            derivedVerifier: expected, createdAtMilliseconds: 1_800_000_000_000
        )

        let hasher = PBKDF2PINHasher()
        #expect(try hasher.matches(pin: "004286", credential: credential))
        #expect(try !hasher.matches(pin: "042860", credential: credential))
        #expect(throws: LocalSetupError.invalidPIN) {
            try hasher.matches(pin: "00428a", credential: credential)
        }
        #expect(throws: LocalSetupError.invalidCredential) {
            try hasher.matches(pin: "004286", credential: PINCredential(
                version: 1, workspaceID: credential.workspaceID, salt: credential.salt,
                rounds: 5_000_001, derivedVerifier: expected, createdAtMilliseconds: credential.createdAtMilliseconds
            ))
        }
    }

    @Test func keychainPINIsAddOnlyAndMalformedItemsFailClosed() throws {
        let id = try ULID.new()
        let store = KeychainPINCredentialStore()
        defer { deleteItem(id) }
        #expect(try store.load(workspaceID: id) == nil)
        let credential = PINCredential(version: 1, workspaceID: id, salt: Data(repeating: 0x41, count: 32), rounds: 600_000, derivedVerifier: Data(repeating: 0x42, count: 32), createdAtMilliseconds: 1_800_000_000_000)
        try store.add(credential)
        #expect(try store.load(workspaceID: id) == credential)
        #expect(throws: LocalSetupError.credentialAlreadyExists) { try store.add(credential) }

        let malformedID = try ULID.new()
        defer { deleteItem(malformedID) }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.sifatulrabbi.iossuperapp",
            kSecAttrAccount as String: "pin.\(malformedID)",
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: Data("malformed".utf8)
        ]
        #expect(SecItemAdd(item as CFDictionary, nil) == errSecSuccess)
        #expect(throws: LocalSetupError.invalidCredential) { try store.load(workspaceID: malformedID) }
    }

    private func deleteItem(_ workspaceID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.sifatulrabbi.iossuperapp",
            kSecAttrAccount as String: "pin.\(workspaceID)"
        ]
        SecItemDelete(query as CFDictionary)
    }
}
