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

    @Test func overlappingBootstrapRetriesShareOneRefreshRotation() async {
        let auth = StubAuth()
        auth.suspendRefresh = true
        let bootstrap = StubBootstrap()
        bootstrap.unauthorizedResponses = 2
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap)

        let signIn = Task { await coordinator.signIn() }
        await auth.waitForRefreshCount(1)
        let retry = Task { await coordinator.retryBootstrap() }
        await bootstrap.waitForRequestCount(2)
        try? await Task.sleep(for: .milliseconds(10))

        #expect(auth.refreshCount == 1)
        auth.suspendRefresh = false
        auth.releaseRefreshes()
        await signIn.value
        await retry.value
        #expect(coordinator.state == .authenticatedSetup(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
    }

    @Test func delayedBootstrapRejectionReusesTheRotatedSession() async {
        let auth = StubAuth()
        auth.suspendRefresh = true
        auth.rejectRefreshOnCall = 2
        let bootstrap = StubBootstrap()
        bootstrap.unauthorizedResponses = 2
        bootstrap.suspendedRequestNumber = 2
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap)

        let signIn = Task { await coordinator.signIn() }
        await auth.waitForRefreshCount(1)
        let retry = Task { await coordinator.retryBootstrap() }
        await bootstrap.waitForSuspendedRequest()

        auth.suspendRefresh = false
        auth.releaseRefreshes()
        await signIn.value
        #expect(coordinator.state == .authenticatedSetup(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))

        bootstrap.releaseSuspendedRequest()
        await retry.value
        #expect(auth.refreshCount == 1)
        #expect(coordinator.state == .authenticatedSetup(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
    }
}

@MainActor private final class StubAuth: AuthProvider {
    var signInCount = 0
    var refreshCount = 0
    var cancelNext = false
    var rejectRefresh = false
    var unavailableRefreshResponses = 0
    var suspendRefresh = false
    var rejectRefreshOnCall: Int?
    private var refreshGates: [CheckedContinuation<Void, Never>] = []
    private var refreshWaitTarget = 0
    private var refreshWaiter: CheckedContinuation<Void, Never>?

    func signIn() async throws -> AuthTokens {
        signInCount += 1
        if cancelNext { throw CancellationError() }
        return AuthTokens(accessToken: "access", refreshToken: "refresh")
    }

    func refresh(_ token: String) async throws -> AuthTokens {
        refreshCount += 1
        if refreshCount >= refreshWaitTarget {
            refreshWaiter?.resume()
            refreshWaiter = nil
        }
        if suspendRefresh {
            await withCheckedContinuation { refreshGates.append($0) }
        }
        if rejectRefresh || refreshCount == rejectRefreshOnCall { throw BootstrapError.unauthorized }
        if unavailableRefreshResponses > 0 {
            unavailableRefreshResponses -= 1
            throw BootstrapError.unavailable
        }
        return AuthTokens(accessToken: "new-access", refreshToken: "new-refresh")
    }

    func waitForRefreshCount(_ target: Int) async {
        if refreshCount >= target { return }
        refreshWaitTarget = target
        await withCheckedContinuation { refreshWaiter = $0 }
    }

    func releaseRefreshes() {
        let gates = refreshGates
        refreshGates.removeAll()
        for gate in gates { gate.resume() }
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
    var suspendedRequestNumber: Int?
    private var requestWaitTarget = 0
    private var requestWaiter: CheckedContinuation<Void, Never>?
    private var suspendedRequestWaiter: CheckedContinuation<Void, Never>?
    private var suspendedRequestGate: CheckedContinuation<Void, Never>?

    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity {
        requestCount += 1
        if requestCount >= requestWaitTarget {
            requestWaiter?.resume()
            requestWaiter = nil
        }
        receivedAccessToken = accessToken
        receivedInstallationID = installationID
        let shouldRejectAsUnauthorized = rejectNextAsUnauthorized || unauthorizedResponses > 0
        rejectNextAsUnauthorized = false
        if unauthorizedResponses > 0 { unauthorizedResponses -= 1 }
        if requestCount == suspendedRequestNumber {
            suspendedRequestWaiter?.resume()
            suspendedRequestWaiter = nil
            await withCheckedContinuation { suspendedRequestGate = $0 }
        }
        if failNext {
            failNext = false
            throw URLError(.notConnectedToInternet)
        }
        if shouldRejectAsUnauthorized {
            throw BootstrapError.unauthorized
        }
        return BootstrapIdentity(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    }

    func waitForRequestCount(_ target: Int) async {
        if requestCount >= target { return }
        requestWaitTarget = target
        await withCheckedContinuation { requestWaiter = $0 }
    }


    func waitForSuspendedRequest() async {
        if suspendedRequestGate != nil { return }
        await withCheckedContinuation { suspendedRequestWaiter = $0 }
    }

    func releaseSuspendedRequest() {
        suspendedRequestGate?.resume()
        suspendedRequestGate = nil
    }
}
