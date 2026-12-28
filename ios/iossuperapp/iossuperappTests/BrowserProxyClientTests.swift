import BrowserModule
import Foundation
import Testing
@testable import iossuperapp

/// The Browser's VPN login (ISA-92): the API gives the login, and the proxy says whether its tunnel is up.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct BrowserProxyClientTests {
    private static let login = #"{"data":{"host":"proxy.example","port":8443,"username":"phone","password":"v1.pass","expires_at":"2026-12-29T00:00:00Z"},"meta":{"request_id":"r"}}"#
    private static let up = #"{"status":"connected","region":"United States"}"#

    @Test func aLoginFromTheAPIAndATunnelThatIsUpMakeAProxy() async throws {
        let server = ProxyFakeServer([(200, Self.login), (200, Self.up)])

        let proxy = try await server.provider().connect()

        #expect(proxy == BrowserProxy(host: "proxy.example", port: 8443, username: "phone", password: "v1.pass", expiresAt: try Date("2026-12-29T00:00:00Z", strategy: .iso8601), region: "United States"))
        #expect(server.requests.map { $0.url?.absoluteString } == ["https://api.example.com/v1/browser-proxy/token", "https://proxy.example:8443/status"])
        #expect(server.requests[0].httpMethod == "POST")
        // The WorkOS token goes to the API alone; the proxy gets only its own login.
        #expect(server.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer access", "Basic " + Data("phone:v1.pass".utf8).base64EncodedString()])
    }

    @Test func anExpiredAccessTokenIsRefreshedOnce() async throws {
        let server = ProxyFakeServer([(401, "{}"), (200, Self.login), (200, Self.up)])
        _ = try await server.provider().connect()
        #expect(server.requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer refreshed")
    }

    @Test func anAccountThatIsNotListedIsToldSo() async {
        let server = ProxyFakeServer([(403, #"{"error":{"code":"browser_proxy_not_allowed","message":""}}"#)])
        await #expect(throws: BrowserProxyError.notAllowed) { try await server.provider().connect() }
    }

    @Test(arguments: [
        [(503, "{}")],
        [(200, "not json")],
        [(200, login), (200, #"{"status":"unavailable","region":"United States"}"#)],
        [(200, login), (401, "")],
        [(200, login), (502, "")],
        [],
    ]) func everythingElseIsUnavailable(_ answers: [(Int, String)]) async {
        let server = ProxyFakeServer(answers)
        await #expect(throws: BrowserProxyError.unavailable) { try await server.provider().connect() }
    }

    @Test func withNoSessionNothingIsSent() async {
        let server = ProxyFakeServer([])
        await #expect(throws: BrowserProxyError.unavailable) { try await server.provider(tokens: nil).connect() }
        #expect(server.requests.isEmpty)
    }
}

/// Answers in order; out of answers means offline.
@MainActor private final class ProxyFakeServer {
    private var answers: [(Int, String)]
    private(set) var requests: [URLRequest] = []

    init(_ answers: [(Int, String)]) { self.answers = answers }

    func provider(tokens: AuthTokens? = AuthTokens(accessToken: "access", refreshToken: "refresh")) -> HTTPBrowserProxyProvider {
        let session = AuthSession(auth: ProxyStubAuth(), sessions: ProxyStubSessions(tokens), installations: ProxyStubInstallation(), bootstrap: ProxyStubBootstrap())
        return HTTPBrowserProxyProvider(authSession: session, apiURL: URL(string: "https://api.example.com")!) { [self] request in
            requests.append(request)
            guard !answers.isEmpty else { throw URLError(.notConnectedToInternet) }
            let (status, body) = answers.removeFirst()
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }
}

@MainActor private final class ProxyStubAuth: AuthProvider {
    func signIn() async throws -> AuthTokens { throw CancellationError() }
    func refresh(_ token: String) async throws -> AuthTokens { AuthTokens(accessToken: "refreshed", refreshToken: "refresh2") }
}

@MainActor private final class ProxyStubSessions: SessionStore {
    private var tokens: AuthTokens?
    init(_ tokens: AuthTokens?) { self.tokens = tokens }
    func save(_ tokens: AuthTokens) async throws { self.tokens = tokens }
    func load() async throws -> AuthTokens? { tokens }
    func saveAccountID(_ accountID: String?) async throws {}
    func loadAccountID() async throws -> String? { nil }
    func clear() async throws { tokens = nil }
}

@MainActor private final class ProxyStubInstallation: InstallationStore {
    func installationID() async throws -> String { "01ARZ3NDEKTSV4RRFFQ69G5FAV" }
}

@MainActor private final class ProxyStubBootstrap: BootstrapClient {
    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity { throw BootstrapError.unavailable }
}
