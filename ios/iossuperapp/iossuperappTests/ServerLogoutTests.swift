import Foundation
import Testing
@testable import iossuperapp

/// A scripted Go API logout (ISA-44), shared by the AuthSession, coordinator, and session-check tests.
@MainActor final class RecordingServerLogout: ServerLogoutClient {
    enum Behavior {
        case succeed
        /// Throws as if offline.
        case fail
        /// Never answers and ignores cancellation, until `releaseHung()`.
        case hang
        /// The first call answers 401; later ones succeed.
        case unauthorizedOnce
        /// The first call hangs (ignoring cancellation) until `releaseHung()`, then answers 401; later ones succeed.
        case hangThenUnauthorized
    }

    var behavior: Behavior
    private(set) var accessTokens: [String] = []
    private(set) var installationIDs: [String] = []
    /// Runs on every call, while it is out.
    var onCall: (() -> Void)?
    private var hung: [CheckedContinuation<Void, Never>] = []

    init(_ behavior: Behavior = .succeed) { self.behavior = behavior }

    var callCount: Int { accessTokens.count }

    func logOut(accessToken: String, installationID: String) async throws {
        accessTokens.append(accessToken)
        installationIDs.append(installationID)
        onCall?()
        switch behavior {
        case .succeed:
            return
        case .fail:
            throw URLError(.notConnectedToInternet)
        case .hang:
            await withCheckedContinuation { hung.append($0) }
        case .unauthorizedOnce:
            if accessTokens.count == 1 { throw ServerAuthError.unauthorized }
        case .hangThenUnauthorized:
            guard accessTokens.count == 1 else { return }
            await withCheckedContinuation { hung.append($0) }
            throw ServerAuthError.unauthorized
        }
    }

    func releaseHung() {
        let waiting = hung
        hung.removeAll()
        for continuation in waiting { continuation.resume() }
    }
}

/// The server-logout timeout's timer, fired by hand (ISA-63). A test that waits out a real 100 ms timer and then checks
/// the elapsed wall-clock time fails on a busy simulator; with this one the test says when the timeout passes. Each sleep
/// waits for `fire()` and ignores cancellation, so use it only where the logout hangs and the test fires the timer.
@MainActor final class ManualLogoutTimer {
    /// The durations asked for, one per timeout started.
    private(set) var requested: [Duration] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// What `AuthSession` gets as its `serverLogoutSleep`.
    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in await self.wait(duration) }
    }

    /// Ends every sleep started so far, as if its time had passed.
    func fire() {
        let started = waiting
        waiting.removeAll()
        for continuation in started { continuation.resume() }
    }

    private func wait(_ duration: Duration) async {
        requested.append(duration)
        await withCheckedContinuation { waiting.append($0) }
    }
}

/// The URLSession adapter for `POST /v1/auth/logout`.
@MainActor
struct HTTPServerLogoutClientTests {
    @Test(.timeLimit(.minutes(1))) func sendsTheBearerTokenAndTheUppercasedInstallationID() async throws {
        var sent: URLRequest?
        let client = HTTPServerLogoutClient(apiURL: URL(string: "https://api.example.test")!) { request in
            sent = request
            return (Data(#"{"data":{"signed_out":true,"session_revoked":true},"meta":{"request_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV"}}"#.utf8), Self.response(request, 200))
        }

        try await client.logOut(accessToken: "access-token", installationID: "01arz3ndektsv4rrffq69g5fav")

        let request = try #require(sent)
        #expect(request.url == URL(string: "https://api.example.test/v1/auth/logout"))
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access-token")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: String]
        #expect(body == ["installation_id": "01ARZ3NDEKTSV4RRFFQ69G5FAV"])
    }

    @Test(.timeLimit(.minutes(1))) func a401IsUnauthorizedSoTheSessionRefreshesOnce() async {
        let client = HTTPServerLogoutClient(apiURL: URL(string: "https://api.example.test")!) { (Data(), Self.response($0, 401)) }

        await #expect(throws: ServerAuthError.unauthorized) {
            try await client.logOut(accessToken: "access-token", installationID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [400, 403, 413, 500, 503])
    func anyOtherStatusIsAFailure(_ status: Int) async {
        let client = HTTPServerLogoutClient(apiURL: URL(string: "https://api.example.test")!) { (Data(), Self.response($0, status)) }

        await #expect(throws: BootstrapError.unavailable) {
            try await client.logOut(accessToken: "access-token", installationID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        }
    }

    private nonisolated static func response(_ request: URLRequest, _ status: Int) -> URLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }
}
