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
    /// The host is judged decoded, as `URLSession` connects to it: `evil%2Ecom` is `evil.com`.
    static func serverURL(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text, encodingInvalidCharacters: false), let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
              let host = url.host(percentEncoded: false), !host.isEmpty, url.user() == nil, url.password() == nil, url.fragment() == nil,
              scheme == "wss" || isPrivate(host: host.lowercased())
        else { return nil }
        return url
    }

    /// An IP address of a private network, a name with no domain (`localhost`, a machine on the home network), or a
    /// `.local` or Tailscale name. Anything else is on the public internet.
    private static func isPrivate(host: String) -> Bool {
        if let address = IPv4Address(host) { return isPrivate(address) }
        if let address = IPv6Address(host) { return isPrivate(address) }
        guard host.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || "-_.".utf8.contains($0) }) else { return false }
        return !host.contains(".") || host.hasSuffix(".local") || host.hasSuffix(".ts.net")
    }

    private static func isPrivate(_ address: IPv4Address) -> Bool {
        let bytes = [UInt8](address.rawValue)
        return switch (bytes[0], bytes[1]) {
        case (127, _), (10, _), (172, 16...31), (192, 168), (169, 254): true
        // Tailscale's addresses, from the range set aside for carriers.
        case (100, 64...127): true
        default: false
        }
    }

    /// This device, link-local (`fe80::/10`), or a unique local address (`fc00::/7`, which Tailscale's are in).
    private static func isPrivate(_ address: IPv6Address) -> Bool {
        let bytes = [UInt8](address.rawValue)
        return address == .loopback || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) || bytes[0] & 0xFE == 0xFC
    }

    /// Visible ASCII only, since the token goes into an HTTP header; nil for anything else, or nothing.
    static func token(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        return text
    }
}

/// An access token and the one server it may be sent to. They are stored as one item, so no failed write, and no address
/// saved later, can pair the token with another server.
struct TerminalToken: Codable, Sendable, Equatable {
    let value: String
    private let server: String

    init(_ value: String, for url: URL) {
        self.value = value
        server = Self.server(of: url)
    }

    func belongs(to url: URL) -> Bool { server == Self.server(of: url) }

    /// The scheme, host and port; the path doesn't matter. The host is decoded, as `URLSession` connects to it.
    private static func server(of url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        return "\(scheme)://\(url.host(percentEncoded: false)?.lowercased() ?? ""):\(url.port ?? (scheme == "wss" ? 443 : 80))"
    }
}

/// Keeps one account's access token.
protocol TerminalTokenStore: Sendable {
    func load() throws -> TerminalToken?
    func save(_ token: TerminalToken) throws
    /// Removing what isn't there is success.
    func delete() throws
}

/// The Keychain's own error, as its number only.
struct TerminalKeychainError: Error, Equatable {
    let status: OSStatus
}

/// The token in the Keychain, named by the account's workspace ID alone, so the module's cleanup finds it without the
/// module running. Readable only while this iPhone is unlocked, and never copied to another device or a backup. The item's
/// data is `{"server": "<scheme>://<host>:<port>", "value": "<token>"}`.
struct KeychainTerminalTokenStore: TerminalTokenStore {
    static let service = "com.sifatulrabbi.iossuperapp.module.core.terminal"

    let workspaceID: String

    private var selector: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: workspaceID]
    }

    /// An item in any other shape names no server its token may go to, so it counts as none; the next save replaces it.
    func load() throws -> TerminalToken? {
        var query = selector
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw TerminalKeychainError(status: status) }
        return try? JSONDecoder().decode(TerminalToken.self, from: data)
    }

    func save(_ token: TerminalToken) throws {
        let data = try JSONEncoder().encode(token)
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
        /// Not always the address's: a save or a Clear Data that failed halfway can leave another server's.
        var token: TerminalToken?

        /// Where to connect, once the address is one and the token is for its server.
        var endpoint: TerminalEndpoint? {
            guard let url = TerminalInput.serverURL(serverURL), let token, token.belongs(to: url) else { return nil }
            return TerminalEndpoint(url: url, token: token.value)
        }
    }

    let settings: ModuleSettings
    let tokens: any TerminalTokenStore

    @concurrent func load() async throws -> Saved {
        Saved(serverURL: try await settings.value(TerminalSettings.self).serverURL, token: try tokens.load())
    }

    /// A nil token keeps the saved one, which is still sent only to its own server. If the second write fails, the saved
    /// address and token don't match, and nothing connects until the user saves again.
    @concurrent func save(serverURL: URL, token: String?) async throws {
        if let token { try tokens.save(TerminalToken(token, for: serverURL)) }
        try await settings.update(TerminalSettings.self) { $0.serverURL = serverURL.absoluteString }
    }
}
