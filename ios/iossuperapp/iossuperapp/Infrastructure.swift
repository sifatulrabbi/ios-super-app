import AuthenticationServices
import Foundation
import Security
import UIKit
import WorkOS

enum AppConfiguration {
    static let redirectURI = "com.sifatulrabbi.iossuperapp://auth/callback"
    static let callbackScheme = "com.sifatulrabbi.iossuperapp"

    static func value(_ key: String) -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty, !value.contains("$(") else {
            fatalError("Missing application configuration: \(key)")
        }
        return value
    }

    static var apiURL: URL { URL(string: "https://\(value("APIHostname"))")! }
}

@MainActor final class WorkOSAuthProvider: NSObject, AuthProvider, ASWebAuthenticationPresentationContextProviding {
    private let client = PublicClient(clientID: AppConfiguration.value("WorkOSClientID"))
    private let refresher = ServerTokenRefresher(apiURL: AppConfiguration.apiURL)
    private var activeSession: ASWebAuthenticationSession?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }

    func signIn() async throws -> AuthTokens {
        let authorization = try client.getAuthorizationUrlWithPKCE(redirectUri: AppConfiguration.redirectURI, provider: "authkit")
        let callback = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let session = ASWebAuthenticationSession(url: authorization.url, callbackURLScheme: AppConfiguration.callbackScheme) { [weak self] url, error in
                self?.activeSession = nil
                if let error {
                    let nsError = error as NSError
                    continuation.resume(throwing: nsError.domain == ASWebAuthenticationSessionError.errorDomain && nsError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue ? CancellationError() : error)
                } else if let url {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(throwing: URLError(.badServerResponse))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = true
            activeSession = session
            if !session.start() {
                activeSession = nil
                continuation.resume(throwing: URLError(.cannotLoadFromNetwork))
            }
        }
        guard callback.scheme == AppConfiguration.callbackScheme,
              callback.host == "auth", callback.path == "/callback",
              let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
              query.first(where: { $0.name == "state" })?.value == authorization.state,
              let code = query.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw URLError(.badServerResponse)
        }
        let result = try await client.authenticateWithCode(code: code, codeVerifier: authorization.codeVerifier)
        return AuthTokens(accessToken: result.accessToken, refreshToken: result.refreshToken)
    }

    func refresh(_ token: String) async throws -> AuthTokens {
        try await refresher.refresh(token)
    }
}

@MainActor struct ServerTokenRefresher {
    typealias Send = (URLRequest) async throws -> (Data, URLResponse)

    private let apiURL: URL
    private let send: Send

    init(apiURL: URL, send: @escaping Send = { try await URLSession.shared.data(for: $0) }) {
        self.apiURL = apiURL
        self.send = send
    }

    func refresh(_ token: String) async throws -> AuthTokens {
        var request = URLRequest(url: apiURL.appending(path: "v1/auth/refresh"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["refresh_token": token])
        let (data, response) = try await send(request)
        guard let response = response as? HTTPURLResponse else {
            throw BootstrapError.unavailable
        }
        if response.statusCode == 401 {
            throw ServerAuthError.unauthorized
        }
        guard response.statusCode == 200 else { throw BootstrapError.unavailable }
        let envelope = try JSONDecoder().decode(RefreshEnvelope.self, from: data)
        return AuthTokens(accessToken: envelope.data.accessToken, refreshToken: envelope.data.refreshToken)
    }
}

/// `POST /v1/auth/logout` (ISA-44). Called only through `AuthSession.endServerSession()`, which bounds how long a
/// sign-out waits for it. Reads nothing from the body: a 200 is all it needs. Never logs the token.
@MainActor struct HTTPServerLogoutClient: ServerLogoutClient {
    typealias Send = (URLRequest) async throws -> (Data, URLResponse)

    private let apiURL: URL
    private let send: Send

    init(apiURL: URL, send: @escaping Send = { try await URLSession.shared.data(for: $0) }) {
        self.apiURL = apiURL
        self.send = send
    }

    func logOut(accessToken: String, installationID: String) async throws {
        var request = URLRequest(url: apiURL.appending(path: "v1/auth/logout"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(["installation_id": installationID.uppercased()])
        let (_, response) = try await send(request)
        guard let response = response as? HTTPURLResponse else { throw BootstrapError.unavailable }
        if response.statusCode == 401 { throw ServerAuthError.unauthorized }
        guard response.statusCode == 200 else { throw BootstrapError.unavailable }
    }
}

private struct RefreshEnvelope: Decodable {
    struct Tokens: Decodable {
        let accessToken: String
        let refreshToken: String
        enum CodingKeys: String, CodingKey { case accessToken = "access_token", refreshToken = "refresh_token" }
    }
    let data: Tokens
}

private enum SecureItem {
    static let service = "com.sifatulrabbi.iossuperapp"

    static func load(_ account: String) throws -> Data? {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return data
    }

    static func save(_ data: Data, account: String) throws {
        let selector: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        let updated = SecItemUpdate(selector as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw KeychainError(status: updated) }
        var item = selector
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
    }

    static func delete(_ account: String) throws {
        let selector: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        let status = SecItemDelete(selector as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

private struct KeychainError: Error { let status: OSStatus }

@MainActor struct KeychainSessionStore: SessionStore {
    let account: String

    init(account: String = "session") { self.account = account }

    func save(_ tokens: AuthTokens) async throws {
        try SecureItem.save(JSONEncoder().encode(tokens), account: account)
    }
    func load() async throws -> AuthTokens? {
        guard let data = try SecureItem.load(account) else { return nil }
        return try JSONDecoder().decode(AuthTokens.self, from: data)
    }
    private var accountIDItem: String { "\(account).account-id" }

    func saveAccountID(_ accountID: String?) async throws {
        if let accountID {
            try SecureItem.save(Data(accountID.utf8), account: accountIDItem)
        } else {
            try SecureItem.delete(accountIDItem)
        }
    }
    func loadAccountID() async throws -> String? {
        try SecureItem.load(accountIDItem).flatMap { String(data: $0, encoding: .utf8) }
    }
    func clear() async throws {
        // The binding first: tokens left without a binding are never trusted for an account.
        try SecureItem.delete(accountIDItem)
        try SecureItem.delete(account)
    }
}

@MainActor struct KeychainInstallationStore: InstallationStore {
    let account: String

    init(account: String = "installation") { self.account = account }

    func installationID() async throws -> String {
        if let data = try SecureItem.load(account), let value = String(data: data, encoding: .utf8) { return value }
        let value = try ULID.new()
        try SecureItem.save(Data(value.utf8), account: account)
        return value
    }
}

nonisolated enum ULID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    static func new() throws -> String {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<6 { bytes[index] = UInt8((now >> (40 - index * 8)) & 0xff) }
        guard SecRandomCopyBytes(kSecRandomDefault, 10, &bytes[6]) == errSecSuccess else { throw KeychainError(status: errSecInternalError) }
        var output = ""
        for character in 0..<26 {
            var digit = 0
            for bit in 0..<5 {
                let source = character * 5 + bit - 2
                digit <<= 1
                if source >= 0 && source < 128 {
                    digit |= Int((bytes[source / 8] >> (7 - source % 8)) & 1)
                }
            }
            output.append(alphabet[digit])
        }
        return output
    }
}

@MainActor struct HTTPBootstrapClient: BootstrapClient {
    private struct Input: Encodable {
        struct Device: Encodable {
            let platform = "ios"
            let model = "iPhone"
            let osVersion = UIDevice.current.systemVersion
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1"
            let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
            enum CodingKeys: String, CodingKey { case platform, model, osVersion = "os_version", appVersion = "app_version", appBuild = "app_build" }
        }
        let installationID: String
        let device = Device()
        enum CodingKeys: String, CodingKey { case installationID = "installation_id", device }
    }
    private nonisolated struct Envelope: Decodable {
        struct Identity: Decodable {
            let accountID: String
            let deviceID: String
            /// Absent when the server couldn't read it from WorkOS. The client never reads it from a token.
            let email: String?
            enum CodingKeys: String, CodingKey { case accountID = "account_id", deviceID = "device_id", email }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                accountID = try container.decode(String.self, forKey: .accountID)
                deviceID = try container.decode(String.self, forKey: .deviceID)
                // Lenient: the email is only a label, so a malformed one is dropped and never fails the bootstrap.
                email = (try? container.decodeIfPresent(String.self, forKey: .email)) ?? nil
            }
        }
        let data: Identity
    }

    /// The identity in a 200 response body.
    nonisolated static func identity(from data: Data) throws -> BootstrapIdentity {
        let identity = try JSONDecoder().decode(Envelope.self, from: data).data
        return BootstrapIdentity(accountID: identity.accountID, deviceID: identity.deviceID, email: AccountDisplay.normalizedEmail(identity.email))
    }

    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity {
        var request = URLRequest(url: AppConfiguration.apiURL.appending(path: "v1/device/bootstrap"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(Input(installationID: installationID))
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw BootstrapError.unavailable }
        if let failure = Self.failure(statusCode: response.statusCode) { throw failure }
        return try Self.identity(from: data)
    }

    /// What a bootstrap status other than 200 means. Only a 401 speaks about the session (AuthSession refreshes once and
    /// retries); 5xx is `unavailable`; anything else (another 4xx, an unexpected 1xx-3xx) is `refused`. Sign-in shows
    /// `refused` exactly as it showed the old `rejected` for these; the session check treats it as transient.
    nonisolated static func failure(statusCode: Int) -> Error? {
        switch statusCode {
        case 200: nil
        case 401: ServerAuthError.unauthorized
        case 500...: BootstrapError.unavailable
        default: BootstrapError.refused
        }
    }
}
