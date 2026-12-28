import BrowserModule
import Foundation

/// Gets the Browser's VPN proxy (ISA-92): a short-lived login from the Go API, through `AuthSession.authorizedRequest`, so
/// a 401 refreshes the session once and retries; then the proxy's own word that its VPN tunnel is up. The WorkOS token
/// goes to the API only, never to the proxy or the Browser. Never logs the login.
@MainActor struct HTTPBrowserProxyProvider: BrowserProxyProvider {
    typealias Send = @MainActor (URLRequest) async throws -> (Data, URLResponse)

    private let authSession: AuthSession
    private let apiURL: URL
    private let send: Send

    init(authSession: AuthSession, apiURL: URL, send: @escaping Send = { try await URLSession.shared.data(for: $0) }) {
        self.authSession = authSession
        self.apiURL = apiURL
        self.send = send
    }

    private nonisolated struct LoginEnvelope: Decodable {
        struct Login: Decodable {
            let host: String
            let port: UInt16
            let username: String
            let password: String
            let expiresAt: Date
            enum CodingKeys: String, CodingKey { case host, port, username, password, expiresAt = "expires_at" }
        }
        let data: Login
    }

    private nonisolated struct Status: Decodable {
        let status: String
        let region: String
    }

    func connect() async throws -> BrowserProxy {
        do {
            let login = try await login()
            let status = try await status(login)
            return BrowserProxy(host: login.host, port: login.port, username: login.username, password: login.password, expiresAt: login.expiresAt, region: status.region)
        } catch let error as BrowserProxyError {
            throw error
        } catch {
            throw BrowserProxyError.unavailable
        }
    }

    private func login() async throws -> LoginEnvelope.Login {
        try await authSession.authorizedRequest { [apiURL, send] accessToken in
            var request = URLRequest(url: apiURL.appending(path: "v1/browser-proxy/token"), timeoutInterval: 15)
            request.httpMethod = "POST"
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await send(request)
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200:
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return try decoder.decode(LoginEnvelope.self, from: data).data
            case 401: throw ServerAuthError.unauthorized
            case 403: throw BrowserProxyError.notAllowed
            default: throw BrowserProxyError.unavailable
            }
        }
    }

    private func status(_ login: LoginEnvelope.Login) async throws -> Status {
        var address = URLComponents()
        (address.scheme, address.host, address.port, address.path) = ("https", login.host, Int(login.port), "/status")
        guard let url = address.url else { throw BrowserProxyError.unavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Basic " + Data("\(login.username):\(login.password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        let (data, response) = try await send(request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BrowserProxyError.unavailable }
        let status = try JSONDecoder().decode(Status.self, from: data)
        guard status.status == "connected" else { throw BrowserProxyError.unavailable }
        return status
    }
}
