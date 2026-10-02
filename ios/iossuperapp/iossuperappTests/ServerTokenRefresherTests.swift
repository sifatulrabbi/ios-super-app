import Foundation
import Testing
@testable import iossuperapp

@MainActor
struct ServerTokenRefresherTests {
    @Test func temporaryServerFailuresRemainRecoverable() async {
        for statusCode in [429, 503] {
            let refresher = makeRefresher(statusCode: statusCode)
            var caught: BootstrapError?

            do {
                _ = try await refresher.refresh("refresh-token")
            } catch let error as BootstrapError {
                caught = error
            } catch {
                Issue.record("Unexpected error: \(error)")
            }

            #expect(caught == .unavailable)
        }
    }

    @Test func rejectedRefreshRequiresAuthentication() async {
        let refresher = makeRefresher(statusCode: 401)
        var caught: ServerAuthError?

        do {
            _ = try await refresher.refresh("refresh-token")
        } catch let error as ServerAuthError {
            caught = error
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(caught == .unauthorized)
    }

    private func makeRefresher(statusCode: Int) -> ServerTokenRefresher {
        let apiURL = URL(string: "https://api.example.test")!
        return ServerTokenRefresher(apiURL: apiURL) { request in
            #expect(request.url == URL(string: "https://api.example.test/v1/auth/refresh"))
            let response = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }
    }
}
