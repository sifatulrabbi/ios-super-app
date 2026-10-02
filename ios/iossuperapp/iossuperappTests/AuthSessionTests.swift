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
