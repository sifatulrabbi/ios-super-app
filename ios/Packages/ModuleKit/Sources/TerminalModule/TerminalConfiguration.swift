import Foundation
import Network
import Security
import ModuleKit

/// The Terminal's typed, shell-owned settings: the server's address. The format version lives here and nowhere else.
/// Version 1's shape is `{"serverURL": "<text>"}`, empty until the user sets it up (pinned by `TerminalConfigurationTests`).
/// The access token is a secret, so it is not here but in the Keychain (`TerminalTokenStore`).
enum TerminalSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable {
        var serverURL: String
    }

    static let defaultValue = Value(serverURL: "")
    static let schemaVersion = 1
}

/// What the user typed, checked. Only the shape: whether the server is there shows when the terminal connects.
enum TerminalInput {
    /// A `ws://` or `wss://` address with a host, and no user, password or fragment, or nil. `ws://` sends the token
    /// unencrypted, so it is taken only where the network is this device's, the home's or a VPN's; see `isPrivate`.
    static func serverURL(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text, encodingInvalidCharacters: false), let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
              let host = url.host(), !host.isEmpty, url.user() == nil, url.password() == nil, url.fragment() == nil,
              scheme == "wss" || isPrivate(host: host.lowercased())
        else { return nil }
        return url
    }

    /// An IP address, a name with no domain (`localhost`, a machine on the home network), or a `.local` or Tailscale name.
    /// Any other name is on the public internet. An IP address is taken as it is: a public one is the user's to know.
    private static func isPrivate(host: String) -> Bool {
        !host.contains(".") || host.hasSuffix(".local") || host.hasSuffix(".ts.net") || IPv4Address(host) != nil
    }

    /// Visible ASCII only, since the token goes into an HTTP header; nil for anything else, or nothing.
    static func token(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        return text
    }
}

/// Keeps one account's access token.
protocol TerminalTokenStore: Sendable {
    func load() throws -> String?
    func save(_ token: String) throws
    /// Removing what isn't there is success.
    func delete() throws
}

/// The Keychain's own error, as its number only.
struct TerminalKeychainError: Error, Equatable {
    let status: OSStatus
}

/// The token in the Keychain, named by the account's workspace ID alone, so the module's cleanup finds it without the
/// module running. Readable only while this iPhone is unlocked, and never copied to another device or a backup.
struct KeychainTerminalTokenStore: TerminalTokenStore {
    static let service = "com.sifatulrabbi.iossuperapp.module.core.terminal"

    let workspaceID: String

    private var selector: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: workspaceID]
    }

    func load() throws -> String? {
        var query = selector
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw TerminalKeychainError(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    func save(_ token: String) throws {
        let data = Data(token.utf8)
        let updated = SecItemUpdate(selector as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw TerminalKeychainError(status: updated) }
        var item = selector
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw TerminalKeychainError(status: added) }
    }

    func delete() throws {
        let status = SecItemDelete(selector as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TerminalKeychainError(status: status) }
    }
}

/// The saved address and token together. Both calls run off the main actor, where the Keychain may wait.
struct TerminalConfiguration: Sendable {
    struct Saved: Sendable, Equatable {
        var serverURL: String
        var token: String?

        /// Where to connect, once both parts are there and the address is one.
        var endpoint: TerminalEndpoint? {
            guard let url = TerminalInput.serverURL(serverURL), let token else { return nil }
            return TerminalEndpoint(url: url, token: token)
        }
    }

    let settings: ModuleSettings
    let tokens: any TerminalTokenStore

    @concurrent func load() async throws -> Saved {
        Saved(serverURL: try await settings.value(TerminalSettings.self).serverURL, token: try tokens.load())
    }

    /// A nil token keeps the saved one. The token goes first: if the address then fails to save, the old address gets a
    /// token it refuses, where the other order would send the old token to the new address.
    @concurrent func save(serverURL: URL, token: String?) async throws {
        if let token { try tokens.save(token) }
        try await settings.update(TerminalSettings.self) { $0.serverURL = serverURL.absoluteString }
    }
}
