import Foundation
import Testing
@testable import iossuperapp

@MainActor
struct RootCoordinatorTests {
    @Test func signInReachesSetupOnlyAfterBootstrap() async {
        let auth = StubAuth()
        let sessions = StubSessions()
        let installations = StubInstallations()
        let bootstrap = StubBootstrap()
        let coordinator = RootCoordinator(
            auth: auth,
            sessions: sessions,
            installations: installations,
            bootstrap: bootstrap
        )

        await coordinator.signIn()

        #expect(coordinator.state == .authenticatedSetup(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        #expect(sessions.saved == AuthTokens(accessToken: "access", refreshToken: "refresh"))
        #expect(bootstrap.receivedAccessToken == "access")
        #expect(bootstrap.receivedInstallationID == "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    }

    @Test func bootstrapFailureCanRetryWithoutSigningInAgain() async {
        let auth = StubAuth()
        let sessions = StubSessions()
        let bootstrap = StubBootstrap()
        bootstrap.failNext = true
        let coordinator = RootCoordinator(
            auth: auth,
            sessions: sessions,
            installations: StubInstallations(),
            bootstrap: bootstrap
        )

        await coordinator.signIn()
        #expect(coordinator.state == .recoverableError)

        await coordinator.retryBootstrap()
        #expect(coordinator.state == .authenticatedSetup(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        #expect(auth.signInCount == 1)
        #expect(bootstrap.requestCount == 2)
    }

    @Test func expiredAccessTokenRotatesAndBootstrapsWithNewToken() async {
        let auth = StubAuth()
        let sessions = StubSessions()
        let bootstrap = StubBootstrap()
        bootstrap.rejectNextAsUnauthorized = true
        let coordinator = RootCoordinator(auth: auth, sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap)

        await coordinator.signIn()

        #expect(auth.refreshCount == 1)
        #expect(sessions.saved == AuthTokens(accessToken: "new-access", refreshToken: "new-refresh"))
        #expect(bootstrap.receivedAccessToken == "new-access")
        #expect(coordinator.state == .authenticatedSetup(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
    }

    @Test func cancelledSignInLeavesSignedOut() async {
        let auth = StubAuth()
        auth.cancelNext = true
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap())

        await coordinator.signIn()

        #expect(coordinator.state == .signedOut)
    }

    @Test func rejectedRefreshRequiresNewSignIn() async {
        let auth = StubAuth()
        auth.rejectRefresh = true
        let bootstrap = StubBootstrap()
        bootstrap.rejectNextAsUnauthorized = true
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap)

        await coordinator.signIn()

        #expect(coordinator.state == .signInRequired)
        #expect(bootstrap.requestCount == 1)
    }

    @Test func freshWorkOSTokenRejectedByServerIsNotShownAsNetworkFailure() async {
        let auth = StubAuth()
        let bootstrap = StubBootstrap()
        bootstrap.unauthorizedResponses = 2
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap)

        await coordinator.signIn()

        #expect(auth.refreshCount == 1)
        #expect(bootstrap.requestCount == 2)
        #expect(coordinator.state == .serverRejected)
    }

    @Test func temporaryRefreshFailureCanRetryWithoutSigningInAgain() async {
        let auth = StubAuth()
        auth.unavailableRefreshResponses = 1
        let bootstrap = StubBootstrap()
        bootstrap.unauthorizedResponses = 2
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap)

        await coordinator.signIn()
        #expect(coordinator.state == .recoverableError)

        await coordinator.retryBootstrap()
        #expect(auth.signInCount == 1)
        #expect(auth.refreshCount == 2)
        #expect(bootstrap.requestCount == 3)
        #expect(coordinator.state == .authenticatedSetup(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
    }
}

@MainActor private final class StubAuth: AuthProvider {
    var signInCount = 0
    var refreshCount = 0
    var cancelNext = false
    var rejectRefresh = false
    var unavailableRefreshResponses = 0

    func signIn() async throws -> AuthTokens {
        signInCount += 1
        if cancelNext { throw CancellationError() }
        return AuthTokens(accessToken: "access", refreshToken: "refresh")
    }

    func refresh(_ token: String) async throws -> AuthTokens {
        refreshCount += 1
        if rejectRefresh { throw BootstrapError.unauthorized }
        if unavailableRefreshResponses > 0 {
            unavailableRefreshResponses -= 1
            throw BootstrapError.unavailable
        }
        return AuthTokens(accessToken: "new-access", refreshToken: "new-refresh")
    }
}

@MainActor private final class StubSessions: SessionStore {
    var saved: AuthTokens?

    func save(_ tokens: AuthTokens) async throws {
        saved = tokens
    }

    func load() async throws -> AuthTokens? { saved }
}

@MainActor private final class StubInstallations: InstallationStore {
    func installationID() async throws -> String { "01ARZ3NDEKTSV4RRFFQ69G5FAV" }
}

@MainActor private final class StubBootstrap: BootstrapClient {
    var receivedAccessToken: String?
    var receivedInstallationID: String?
    var requestCount = 0
    var failNext = false
    var rejectNextAsUnauthorized = false
    var unauthorizedResponses = 0

    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity {
        requestCount += 1
        receivedAccessToken = accessToken
        receivedInstallationID = installationID
        if failNext {
            failNext = false
            throw URLError(.notConnectedToInternet)
        }
        if rejectNextAsUnauthorized {
            rejectNextAsUnauthorized = false
            throw BootstrapError.unauthorized
        }
        if unauthorizedResponses > 0 {
            unauthorizedResponses -= 1
            throw BootstrapError.unauthorized
        }
        return BootstrapIdentity(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    }
}
