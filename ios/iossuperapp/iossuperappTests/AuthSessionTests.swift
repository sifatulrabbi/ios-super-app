import Foundation
import Testing
@testable import iossuperapp

@MainActor
struct AuthSessionTests {
    private let old = AuthTokens(accessToken: "access", refreshToken: "refresh")
    private let rotated = AuthTokens(accessToken: "new-access", refreshToken: "new-refresh")

    // MARK: Confirming a session

    @Test(.timeLimit(.minutes(1))) func signInClearsTheBindingBeforeSavingTokensThenBindsTheConfirmedAccount() async {
        let sessions = RecordingSessions()
        sessions.accountID = "user_previous"
        let bootstrap = ScriptedBootstrap()
        let session = AuthSession(auth: ScriptedAuth(), sessions: sessions, installations: FixedInstallation(), bootstrap: bootstrap)
        var bootstrapsAtWillBootstrap: Int?

        let outcome = await session.signIn(willBootstrap: { bootstrapsAtWillBootstrap = bootstrap.tokens.count })

        #expect(outcome == .confirmed(BootstrapIdentity(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")))
        // A crash between the two Keychain writes must never pair the new tokens with the previous account.
        #expect(sessions.writes == ["account:nil", "tokens:access", "account:user_server"])
        #expect(bootstrapsAtWillBootstrap == 0)
    }

    @Test(.timeLimit(.minutes(1))) func rejectedRefreshAsksForANewSignIn() async {
        let auth = ScriptedAuth()
        auth.rejectRefresh = true
        let bootstrap = ScriptedBootstrap()
        bootstrap.unauthorizedResponses = 1
        let session = AuthSession(auth: auth, sessions: RecordingSessions(), installations: FixedInstallation(), bootstrap: bootstrap)

        let outcome = await session.signIn()

        #expect(outcome == .rejected)
        #expect(auth.refreshCount == 1)
        #expect(bootstrap.tokens == ["access"])
    }

    @Test(.timeLimit(.minutes(1))) func serverRejectingAFreshlyRefreshedTokenIsServerRejected() async {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        let bootstrap = ScriptedBootstrap()
        bootstrap.unauthorizedResponses = 2
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: bootstrap)

        let outcome = await session.signIn()

        #expect(outcome == .serverRejected)
        #expect(auth.refreshCount == 1)
        #expect(bootstrap.tokens == ["access", "new-access"])
        #expect(sessions.saved == rotated)
    }

    @Test(.timeLimit(.minutes(1))) func lostConnectivityIsTransient() async {
        let bootstrap = ScriptedBootstrap()
        bootstrap.failWith = URLError(.notConnectedToInternet)
        let sessions = RecordingSessions()
        let session = AuthSession(auth: ScriptedAuth(), sessions: sessions, installations: FixedInstallation(), bootstrap: bootstrap)

        #expect(await session.signIn() == .unavailable)
        // The tokens stay saved, so trying again needs no new sign-in.
        #expect(sessions.saved == old)
    }

    @Test(.timeLimit(.minutes(1))) func unavailableRefreshIsTransient() async {
        let auth = ScriptedAuth()
        auth.unavailableRefreshes = 1
        let bootstrap = ScriptedBootstrap()
        bootstrap.unauthorizedResponses = 1
        let sessions = RecordingSessions()
        sessions.saved = old
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: bootstrap)

        #expect(await session.confirmSavedSession() == .unavailable)
        #expect(sessions.saved == old)
    }

    @Test(.timeLimit(.minutes(1))) func cancelledSignInSavesNothing() async {
        let auth = ScriptedAuth()
        auth.cancelSignIn = true
        let sessions = RecordingSessions()
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())

        #expect(await session.signIn() == .cancelled)
        #expect(sessions.writes.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func supersededSignInStopsBeforeSavingTokens() async {
        let sessions = RecordingSessions()
        let bootstrap = ScriptedBootstrap()
        let session = AuthSession(auth: ScriptedAuth(), sessions: sessions, installations: FixedInstallation(), bootstrap: bootstrap)

        #expect(await session.signIn(isCurrent: { false }) == .superseded)
        #expect(sessions.writes.isEmpty)
        #expect(bootstrap.tokens.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func confirmingWithNothingSavedIsNoSession() async {
        let bootstrap = ScriptedBootstrap()
        let session = AuthSession(auth: ScriptedAuth(), sessions: RecordingSessions(), installations: FixedInstallation(), bootstrap: bootstrap)

        #expect(await session.confirmSavedSession() == .noSession)
        #expect(bootstrap.tokens.isEmpty)
    }

    // MARK: Authorized requests

    @Test(.timeLimit(.minutes(1))) func authorizedRequestRefreshesOnceOn401AndPersistsTheRotatedTokens() async throws {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        sessions.saved = old
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())
        var sent: [String] = []

        let answer = try await session.authorizedRequest { token in
            sent.append(token)
            if token == "access" { throw ServerAuthError.unauthorized }
            return "ok"
        }

        #expect(answer == "ok")
        #expect(sent == ["access", "new-access"])
        #expect(auth.refreshCount == 1)
        #expect(sessions.saved == rotated)
    }

    @Test(.timeLimit(.minutes(1))) func authorizedRequestSurfacesASecond401InsteadOfRefreshingAgain() async {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        sessions.saved = old
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())
        var sent: [String] = []

        await #expect(throws: BootstrapError.serverRejected) {
            try await session.authorizedRequest { token -> String in
                sent.append(token)
                throw ServerAuthError.unauthorized
            }
        }
        #expect(sent == ["access", "new-access"])
        #expect(auth.refreshCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func authorizedRequestWithARejectedRefreshThrowsRejected() async {
        let auth = ScriptedAuth()
        auth.rejectRefresh = true
        let sessions = RecordingSessions()
        sessions.saved = old
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())

        await #expect(throws: BootstrapError.rejected) {
            try await session.authorizedRequest { _ -> String in throw ServerAuthError.unauthorized }
        }
        #expect(sessions.saved == old)
    }

    @Test(.timeLimit(.minutes(1))) func authorizedRequestWithoutASessionThrowsNoSession() async {
        let session = AuthSession(auth: ScriptedAuth(), sessions: RecordingSessions(), installations: FixedInstallation(), bootstrap: ScriptedBootstrap())
        var called = false

        await #expect(throws: AuthSessionError.noSession) {
            try await session.authorizedRequest { _ in called = true }
        }
        #expect(!called)
    }

    @Test(.timeLimit(.minutes(1))) func concurrentCallersShareOneRefreshRotation() async throws {
        let auth = ScriptedAuth()
        auth.suspendRefresh = true
        let sessions = RecordingSessions()
        sessions.saved = old
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())
        let request: (String) async throws -> String = { token in
            if token == "access" { throw ServerAuthError.unauthorized }
            return token
        }

        let first = Task { try await session.authorizedRequest(request) }
        await auth.waitForRefreshCount(1)
        // The second caller meets its 401 while the first refresh is still in flight, so the saved tokens are the old ones.
        let second = Task { try await session.authorizedRequest(request) }
        // Load 4 is the second caller's look at the saved tokens after its 401. It goes on to the refresh with no
        // suspension in between, and this wait resumes only once it suspends there, so the first refresh is still held.
        await sessions.waitForLoadCount(4)
        #expect(auth.refreshCount == 1)

        auth.releaseRefreshes()
        let answers = try await [first.value, second.value]

        #expect(answers == ["new-access", "new-access"])
        #expect(auth.refreshCount == 1)
        #expect(sessions.writes == ["tokens:new-access"])
    }

    /// Regression (ISA-35 review): a 401 that came back after a sign-out cleared the session refreshed with the old
    /// refresh token and saved the rotated tokens, quietly bringing back the session the person had ended.
    @Test(.timeLimit(.minutes(1))) func a401AfterSignOutSavesNothingAndIsNoSession() async {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        sessions.saved = old
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())

        await #expect(throws: AuthSessionError.noSession) {
            try await session.authorizedRequest { _ -> String in
                // The sign-out lands while the request is out.
                try await session.clear()
                throw ServerAuthError.unauthorized
            }
        }
        #expect(auth.refreshCount == 0)
        #expect(sessions.saved == nil)
        #expect(sessions.writes == ["clear"])
    }

    /// Regression (ISA-35 review): a refresh already out when sign-out cleared the session saved its rotated tokens
    /// afterwards, bringing the ended session back.
    @Test(.timeLimit(.minutes(1))) func aRefreshInFlightDuringSignOutSavesNothingAndIsNoSession() async throws {
        let auth = ScriptedAuth()
        auth.suspendRefresh = true
        let sessions = RecordingSessions()
        sessions.saved = old
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())

        let request = Task {
            try await session.authorizedRequest { token -> String in
                if token == "access" { throw ServerAuthError.unauthorized }
                return token
            }
        }
        await auth.waitForRefreshCount(1)
        try await session.clear()
        auth.releaseRefreshes()

        await #expect(throws: AuthSessionError.noSession) { try await request.value }
        #expect(sessions.saved == nil)
        #expect(sessions.writes == ["clear"])
    }

    @Test(.timeLimit(.minutes(1))) func confirmingWhenSignedOutMidBootstrapIsNoSession() async {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        sessions.saved = old
        let bootstrap = ScriptedBootstrap()
        bootstrap.unauthorizedResponses = 1
        bootstrap.onRequest = { sessions.saved = nil }
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: bootstrap)

        #expect(await session.confirmSavedSession() == .noSession)
        #expect(auth.refreshCount == 0)
        #expect(sessions.writes.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func supersededDuringBootstrapDoesNotBindTheAccount() async {
        let sessions = RecordingSessions()
        let bootstrap = ScriptedBootstrap()
        var current = true
        bootstrap.onRequest = { current = false }
        let session = AuthSession(auth: ScriptedAuth(), sessions: sessions, installations: FixedInstallation(), bootstrap: bootstrap)

        #expect(await session.signIn(isCurrent: { current }) == .superseded)
        #expect(sessions.writes == ["account:nil", "tokens:access"])
    }

    @Test(.timeLimit(.minutes(1))) func a401AfterAnotherCallerRotatedReusesTheirTokensWithoutRefreshing() async throws {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        sessions.saved = old
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())
        let rotatedElsewhere = rotated
        var sent: [String] = []

        let answer = try await session.authorizedRequest { token in
            sent.append(token)
            if token == "access" {
                // Another caller rotated and saved the tokens while this request was out.
                sessions.saved = rotatedElsewhere
                throw ServerAuthError.unauthorized
            }
            return "ok"
        }

        #expect(answer == "ok")
        #expect(sent == ["access", "new-access"])
        #expect(auth.refreshCount == 0)
        #expect(sessions.writes.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func cancelledConfirmationIsCancelled() async {
        let sessions = RecordingSessions()
        sessions.saved = old
        let bootstrap = ScriptedBootstrap()
        bootstrap.failWith = CancellationError()
        let session = AuthSession(auth: ScriptedAuth(), sessions: sessions, installations: FixedInstallation(), bootstrap: bootstrap)

        #expect(await session.confirmSavedSession() == .cancelled)
        #expect(sessions.writes.isEmpty)
    }

    // MARK: Server logout (ISA-44)

    @Test(.timeLimit(.minutes(1))) func serverLogoutSendsTheSavedTokenAndInstallationAndChangesNothingLocally() async {
        let sessions = RecordingSessions()
        sessions.saved = old
        let logout = RecordingServerLogout()
        let session = AuthSession(auth: ScriptedAuth(), sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap(), serverLogout: logout)

        #expect(await session.endServerSession() == .done)

        #expect(logout.accessTokens == ["access"])
        #expect(logout.installationIDs == ["01ARZ3NDEKTSV4RRFFQ69G5FAV"])
        #expect(sessions.saved == old, "Clearing the session stays the caller's step")
        #expect(sessions.writes.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func serverLogoutRefreshesOnceOnA401AndRetries() async {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        sessions.saved = old
        let logout = RecordingServerLogout(.unauthorizedOnce)
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap(), serverLogout: logout)

        #expect(await session.endServerSession() == .done)

        #expect(auth.refreshCount == 1)
        #expect(logout.accessTokens == ["access", "new-access"])
    }

    @Test(.timeLimit(.minutes(1))) func aFailingServerLogoutIsReportedNeverThrown() async {
        let sessions = RecordingSessions()
        sessions.saved = old
        let logout = RecordingServerLogout(.fail)
        let session = AuthSession(auth: ScriptedAuth(), sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap(), serverLogout: logout)

        #expect(await session.endServerSession() == .failed)
        #expect(logout.callCount == 1)
        #expect(sessions.saved == old)
    }

    /// The timer is fired by hand (ISA-63): this test used to wait out a real 100 ms timeout and check that under 2 s of
    /// wall-clock time had passed, which failed once on a busy simulator. The time limit still catches a sign-out that
    /// never returns.
    @Test(.timeLimit(.minutes(1))) func aHangingServerLogoutTimesOutEvenIfItIgnoresCancellation() async {
        let sessions = RecordingSessions()
        sessions.saved = old
        let logout = RecordingServerLogout(.hang)
        let timer = ManualLogoutTimer()
        let session = AuthSession(auth: ScriptedAuth(), sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap(), serverLogout: logout, serverLogoutSleep: timer.sleep)

        let ending = Task { await session.endServerSession() }
        while logout.callCount == 0 || timer.requested.isEmpty { await Task.yield() }
        timer.fire()

        #expect(await ending.value == .timedOut)
        #expect(timer.requested == [.seconds(3)], "One timeout, the default 3 s")
        #expect(logout.callCount == 1)
        logout.releaseHung()
    }

    @Test(.timeLimit(.minutes(1))) func serverLogoutIsSkippedWithoutAClientOrASession() async {
        let saved = RecordingSessions()
        saved.saved = old
        let noClient = AuthSession(auth: ScriptedAuth(), sessions: saved, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())
        #expect(await noClient.endServerSession() == .skipped)

        let logout = RecordingServerLogout()
        let noSession = AuthSession(auth: ScriptedAuth(), sessions: RecordingSessions(), installations: FixedInstallation(), bootstrap: ScriptedBootstrap(), serverLogout: logout)
        #expect(await noSession.endServerSession() == .skipped)
        #expect(logout.callCount == 0)
    }

    /// Regression (ISA-44): a logout's refresh that hangs past the timeout is still the shared refresh in flight when the
    /// sign-out clears the session. The next sign-in's 401 joined it, got `.noSession` from it, and showed signed out.
    @Test(.timeLimit(.minutes(1))) func aRefreshLeftHangingBySignOutNeverAnswersTheNextSignIn() async throws {
        let auth = ScriptedAuth()
        auth.suspendRefresh = true
        let sessions = RecordingSessions()
        sessions.saved = old
        let logout = RecordingServerLogout(.unauthorizedOnce)
        let bootstrap = ScriptedBootstrap()
        bootstrap.unauthorizedResponses = 1
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: bootstrap, serverLogout: logout, serverLogoutTimeout: .milliseconds(100))

        #expect(await session.endServerSession() == .timedOut)
        #expect(auth.refreshCount == 1)
        try await session.clear()
        auth.suspendRefresh = false

        let outcome = await session.signIn()

        #expect(outcome == .confirmed(BootstrapIdentity(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")))
        #expect(auth.refreshCount == 2, "The sign-in refreshed for itself")
        #expect(sessions.saved == rotated)
        // The old refresh finishing now saves nothing over the new session.
        let writes = sessions.writes
        auth.releaseRefreshes()
        for _ in 0..<10 { await Task.yield() }
        #expect(sessions.writes == writes)
        #expect(sessions.accountID == "user_server")
    }

    /// Regression (ISA-44 review): a timed-out logout is cancelled but may still be out. When its 401 came back after the
    /// next sign-in, it refreshed with that new session's saved tokens and retried, ending the session just started.
    @Test(.timeLimit(.minutes(1))) func aTimedOutLogoutWhose401ComesBackAfterTheNextSignInLeavesThatSessionAlone() async throws {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        sessions.saved = old
        let logout = RecordingServerLogout(.hangThenUnauthorized)
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap(), serverLogout: logout, serverLogoutTimeout: .milliseconds(100))

        #expect(await session.endServerSession() == .timedOut)
        try await session.clear()
        #expect(await session.signIn() == .confirmed(BootstrapIdentity(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")))
        let writes = sessions.writes
        logout.releaseHung()
        for _ in 0..<50 { await Task.yield() }

        #expect(logout.accessTokens == ["access"], "No retry with the new session")
        #expect(auth.refreshCount == 0, "The new session's refresh token is not spent")
        #expect(sessions.writes == writes)
    }

    /// The server logout's sign-out check on its own (ISA-62): the logout is still within its timeout, so it is not
    /// cancelled, when the sign-out clears the session and the next sign-in saves one. Its 401 coming back then must
    /// neither refresh nor retry with the new session.
    @Test(.timeLimit(.minutes(1))) func aLogoutWhose401ComesBackAfterASignOutWithinTheTimeoutLeavesTheNextSessionAlone() async throws {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        sessions.saved = old
        let logout = RecordingServerLogout(.hangThenUnauthorized)
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap(), serverLogout: logout, serverLogoutTimeout: .seconds(30))

        let logoutResult = Task { await session.endServerSession() }
        while logout.callCount == 0 { await Task.yield() }
        try await session.clear()
        #expect(await session.signIn() == .confirmed(BootstrapIdentity(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")))
        let writes = sessions.writes
        logout.releaseHung()

        #expect(await logoutResult.value == .skipped)
        #expect(logout.accessTokens == ["access"], "No retry with the new session")
        #expect(auth.refreshCount == 0, "The new session's refresh token is not spent")
        #expect(sessions.writes == writes)
    }

    /// The server logout's cancellation check on its own (ISA-62): a logout that timed out with no sign-out after it
    /// (the session is still the same one) is cancelled, so its late 401 neither refreshes nor retries.
    @Test(.timeLimit(.minutes(1))) func aTimedOutLogoutWhose401ComesBackWithoutASignOutNeitherRefreshesNorRetries() async {
        let auth = ScriptedAuth()
        let sessions = RecordingSessions()
        sessions.saved = old
        let logout = RecordingServerLogout(.hangThenUnauthorized)
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap(), serverLogout: logout, serverLogoutTimeout: .milliseconds(100))

        #expect(await session.endServerSession() == .timedOut)
        logout.releaseHung()
        for _ in 0..<50 { await Task.yield() }

        #expect(logout.accessTokens == ["access"], "No retry after the timeout")
        #expect(auth.refreshCount == 0, "The refresh token is not spent")
        #expect(sessions.writes.isEmpty)
        #expect(sessions.saved == old)
    }

    /// The refresh a sign-out dropped may finish while a newer one is in flight; it must leave that one shared, so a third
    /// caller joins it rather than spending the same refresh token a second time.
    @Test(.timeLimit(.minutes(1))) func aDroppedRefreshFinishingLateKeepsTheNewerOneShared() async throws {
        let auth = ScriptedAuth()
        auth.suspendRefresh = true
        let sessions = RecordingSessions()
        sessions.saved = old
        let session = AuthSession(auth: auth, sessions: sessions, installations: FixedInstallation(), bootstrap: ScriptedBootstrap())
        let refusesOldToken: (String) async throws -> String = { token in
            if token == "access" { throw ServerAuthError.unauthorized }
            return token
        }

        let dropped = Task { try await session.authorizedRequest(refusesOldToken) }
        await auth.waitForRefreshCount(1)
        try await session.clear()
        // Signed in again; the stubs hand out the same token values.
        sessions.saved = old
        let newer = Task { try await session.authorizedRequest(refusesOldToken) }
        await auth.waitForRefreshCount(2)
        auth.releaseOldestRefresh()
        await #expect(throws: AuthSessionError.noSession) { try await dropped.value }

        auth.suspendRefresh = false
        let third = Task { try await session.authorizedRequest(refusesOldToken) }
        for _ in 0..<50 { await Task.yield() }
        auth.releaseRefreshes()

        #expect(try await newer.value == "new-access")
        #expect(try await third.value == "new-access")
        #expect(auth.refreshCount == 2, "The third caller shared the newer refresh")
    }
}

// MARK: Stubs

@MainActor private final class ScriptedAuth: AuthProvider {
    var refreshCount = 0
    var cancelSignIn = false
    var rejectRefresh = false
    var unavailableRefreshes = 0
    var suspendRefresh = false
    private var refreshGates: [CheckedContinuation<Void, Never>] = []
    private var refreshWaitTarget = 0
    private var refreshWaiter: CheckedContinuation<Void, Never>?

    func signIn() async throws -> AuthTokens {
        if cancelSignIn { throw CancellationError() }
        return AuthTokens(accessToken: "access", refreshToken: "refresh")
    }

    func refresh(_ token: String) async throws -> AuthTokens {
        refreshCount += 1
        if refreshCount >= refreshWaitTarget {
            refreshWaiter?.resume()
            refreshWaiter = nil
        }
        if suspendRefresh { await withCheckedContinuation { refreshGates.append($0) } }
        if rejectRefresh { throw ServerAuthError.unauthorized }
        if unavailableRefreshes > 0 {
            unavailableRefreshes -= 1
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

    func releaseOldestRefresh() {
        guard !refreshGates.isEmpty else { return }
        refreshGates.removeFirst().resume()
    }
}

/// Records every write in order, so tests can check what was persisted before what.
@MainActor private final class RecordingSessions: SessionStore {
    var saved: AuthTokens?
    var accountID: String?
    private(set) var writes: [String] = []
    private var loadCount = 0
    private var loadWaitTarget = 0
    private var loadWaiter: CheckedContinuation<Void, Never>?

    func save(_ tokens: AuthTokens) async throws {
        writes.append("tokens:\(tokens.accessToken)")
        saved = tokens
    }

    func load() async throws -> AuthTokens? {
        loadCount += 1
        if loadCount >= loadWaitTarget {
            loadWaiter?.resume()
            loadWaiter = nil
        }
        return saved
    }

    func saveAccountID(_ accountID: String?) async throws {
        writes.append("account:\(accountID ?? "nil")")
        self.accountID = accountID
    }

    func loadAccountID() async throws -> String? { accountID }

    func clear() async throws {
        writes.append("clear")
        saved = nil
        accountID = nil
    }

    func waitForLoadCount(_ target: Int) async {
        if loadCount >= target { return }
        loadWaitTarget = target
        await withCheckedContinuation { loadWaiter = $0 }
    }
}

@MainActor private final class FixedInstallation: InstallationStore {
    func installationID() async throws -> String { "01ARZ3NDEKTSV4RRFFQ69G5FAV" }
}

@MainActor private final class ScriptedBootstrap: BootstrapClient {
    /// The access token of every request, in order.
    private(set) var tokens: [String] = []
    var unauthorizedResponses = 0
    var failWith: Error?
    /// Runs on every request, while it is out.
    var onRequest: (() -> Void)?

    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity {
        tokens.append(accessToken)
        onRequest?()
        if let failWith { throw failWith }
        if unauthorizedResponses > 0 {
            unauthorizedResponses -= 1
            throw ServerAuthError.unauthorized
        }
        return BootstrapIdentity(accountID: "user_server", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    }
}
