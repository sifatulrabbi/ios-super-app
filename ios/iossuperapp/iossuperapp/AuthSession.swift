import Foundation
import ModuleHost

struct AuthTokens: Codable, Equatable {
    let accessToken: String
    let refreshToken: String
}

nonisolated struct BootstrapIdentity: Equatable, Sendable {
    let accountID: String
    let deviceID: String
    /// The WorkOS user's email as the server read it for the verified user; nil when the server had none. A display
    /// label only: never an identifier, never logged.
    var email: String? = nil
}

@MainActor protocol AuthProvider {
    func signIn() async throws -> AuthTokens
    func refresh(_ token: String) async throws -> AuthTokens
}

@MainActor protocol SessionStore {
    func save(_ tokens: AuthTokens) async throws
    func load() async throws -> AuthTokens?
    /// The WorkOS user the Go API last confirmed for the saved session; nil until the server confirms one.
    func saveAccountID(_ accountID: String?) async throws
    func loadAccountID() async throws -> String?
    /// Signing out: forgets the tokens and the account binding. Local data is untouched.
    func clear() async throws
}

@MainActor protocol InstallationStore {
    func installationID() async throws -> String
}

@MainActor protocol BootstrapClient {
    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity
}

/// The Go API's best-effort logout (ISA-44): marks the installation signed out and revokes the WorkOS session server-side.
@MainActor protocol ServerLogoutClient {
    /// Throws `ServerAuthError.unauthorized` for a 401, so AuthSession refreshes once and retries. Any other failure only
    /// means the server side didn't happen; signing out never depends on it.
    func logOut(accessToken: String, installationID: String) async throws
}

/// What any Go API route throws for a 401: on a request, the access token was refused (AuthSession refreshes once and
/// retries); on the refresh route, the refresh token was refused.
enum ServerAuthError: Error { case unauthorized }

/// `rejected`: WorkOS refused the refresh token, so the session can't be used any more and the person signs in again.
/// `serverRejected`: the server still answered 401 with a freshly refreshed token. `refused`: the server answered
/// another 4xx (a malformed request, a missing route, rate limiting); it says nothing about the session itself.
/// `unavailable`: try again later.
enum BootstrapError: Error { case rejected, unavailable, serverRejected, refused }

enum AuthSessionError: Error, Equatable {
    /// No tokens are saved, so there is nothing to authorize a request with.
    case noSession
}

/// The network side of a WorkOS session: signing in, confirming the session with the Go API, refreshing and saving
/// rotated tokens, and running authorized requests. It never decides what the app shows; callers map its outcomes.
@MainActor final class AuthSession {
    /// How confirming a session ended.
    enum Outcome: Equatable {
        /// The server confirmed this WorkOS user; the session is now bound to its account.
        case confirmed(BootstrapIdentity)
        /// No tokens are saved, or they were cleared (a sign-out) while the server was being asked.
        case noSession
        /// Terminal: the session can't be used any more (WorkOS refused the refresh, or the server refused it), so the
        /// person signs in again.
        case rejected
        /// Terminal for now: the server answered 401 even to a freshly refreshed token.
        case serverRejected
        /// The server refused the request with a 4xx other than 401. Signing in treats it like `rejected`, as it always
        /// has; the session check (ISA-42) treats it as transient, since it doesn't prove the session ended.
        case requestRefused
        /// Transient: the network, the server, or a local Keychain step failed; trying again may work.
        case unavailable
        /// The sign-in or a step of it was cancelled.
        case cancelled
        /// The caller's operation stopped being current, so the session stopped before its next step.
        case superseded
    }

    private let auth: AuthProvider
    private let sessions: SessionStore
    private let installations: InstallationStore
    private let bootstrap: BootstrapClient
    private let serverLogout: (any ServerLogoutClient)?
    private let serverLogoutTimeout: Duration
    private let serverLogoutSleep: @Sendable (Duration) async throws -> Void
    /// The refresh in flight. Every caller that meets a 401 meanwhile waits for it, so one refresh token is spent once.
    private var refreshTask: Task<AuthTokens, Error>?
    /// Advanced by every `clear()`, before the store is cleared, so a refresh or a server logout that started earlier
    /// (holding `clears.current`) knows not to save or retry.
    private let clears = Generations()

    /// `serverLogout`, when set, is what `endServerSession()` calls; nil makes that a no-op. `serverLogoutTimeout` is the
    /// longest a sign-out waits for it, measured by `serverLogoutSleep`: the real `Task.sleep` in the app, and a timer the
    /// test fires by hand in tests, so a timeout never depends on how busy the machine is. It must throw, or return,
    /// once cancelled; the timeout is cancelled when the logout answers first.
    init(auth: AuthProvider, sessions: SessionStore, installations: InstallationStore, bootstrap: BootstrapClient, serverLogout: (any ServerLogoutClient)? = nil, serverLogoutTimeout: Duration = .seconds(3), serverLogoutSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.auth = auth
        self.sessions = sessions
        self.installations = installations
        self.bootstrap = bootstrap
        self.serverLogout = serverLogout
        self.serverLogoutTimeout = serverLogoutTimeout
        self.serverLogoutSleep = serverLogoutSleep
    }

    // MARK: Signing in and confirming

    /// Signs in with WorkOS, saves the tokens, and confirms them with the server. `isCurrent` is checked before each
    /// step that changes something; `willBootstrap` runs just before the server is contacted.
    func signIn(isCurrent: () -> Bool = { true }, willBootstrap: () -> Void = {}) async -> Outcome {
        do {
            let tokens = try await auth.signIn()
            guard isCurrent() else { return .superseded }
            // Clear the old binding first: the two Keychain writes are separate, and a crash between them must not pair new tokens with the old account.
            try await sessions.saveAccountID(nil)
            try await sessions.save(tokens)
            return try await confirm(tokens, isCurrent: isCurrent, willBootstrap: willBootstrap)
        } catch {
            return Self.outcome(for: error)
        }
    }

    /// Confirms the saved session with the server; `.noSession` when nothing is saved.
    func confirmSavedSession(isCurrent: () -> Bool = { true }, willBootstrap: () -> Void = {}) async -> Outcome {
        do {
            guard let tokens = try await sessions.load() else { return .noSession }
            return try await confirm(tokens, isCurrent: isCurrent, willBootstrap: willBootstrap)
        } catch {
            return Self.outcome(for: error)
        }
    }

    private func confirm(_ tokens: AuthTokens, isCurrent: () -> Bool, willBootstrap: () -> Void) async throws -> Outcome {
        let installationID = try await installations.installationID()
        guard isCurrent() else { return .superseded }
        willBootstrap()
        let identity = try await withRefreshOnUnauthorized(tokens) { [bootstrap] accessToken in
            try await bootstrap.bootstrap(accessToken: accessToken, installationID: installationID)
        }
        guard isCurrent() else { return .superseded }
        try await sessions.saveAccountID(identity.accountID)
        return .confirmed(identity)
    }

    // MARK: Authorized requests

    /// Runs `request` with the saved access token. When it throws `ServerAuthError.unauthorized` (a 401), the session is
    /// refreshed once (sharing any refresh already in flight), the rotated tokens are saved, and `request` runs once
    /// more. A refused refresh throws `BootstrapError.rejected`; a second 401 throws `BootstrapError.serverRejected`
    /// rather than refreshing again. No saved session, before the request or when its 401 comes back, throws
    /// `AuthSessionError.noSession`.
    func authorizedRequest<T>(_ request: (String) async throws -> T) async throws -> T {
        guard let tokens = try await sessions.load() else { throw AuthSessionError.noSession }
        return try await withRefreshOnUnauthorized(tokens, request)
    }

    /// `isCurrent` is checked when a 401 comes back: once false, nothing is refreshed or retried (`.noSession`).
    private func withRefreshOnUnauthorized<T>(_ tokens: AuthTokens, isCurrent: () -> Bool = { true }, _ request: (String) async throws -> T) async throws -> T {
        do {
            return try await request(tokens.accessToken)
        } catch ServerAuthError.unauthorized {
            guard isCurrent() else { throw AuthSessionError.noSession }
            let rotated: AuthTokens
            // Signed out meanwhile: refreshing now would save tokens for a session the person just ended.
            guard let current = try await sessions.load() else { throw AuthSessionError.noSession }
            // Another caller may already have rotated the tokens this request was sent with.
            if current != tokens {
                rotated = current
            } else {
                do {
                    rotated = try await refreshSession(using: tokens.refreshToken)
                } catch ServerAuthError.unauthorized {
                    throw BootstrapError.rejected
                }
            }
            do {
                return try await request(rotated.accessToken)
            } catch ServerAuthError.unauthorized {
                throw BootstrapError.serverRejected
            }
        }
    }

    private func refreshSession(using refreshToken: String) async throws -> AuthTokens {
        if let refreshTask { return try await refreshTask.value }
        let session = clears.current
        let task = Task { @MainActor [auth, sessions] in
            let rotated = try await auth.refresh(refreshToken)
            // Signed out while the refresh was out: saving now would bring back the session the person just ended.
            guard session.isCurrent else { throw AuthSessionError.noSession }
            try await sessions.save(rotated)
            return rotated
        }
        refreshTask = task
        // Only this refresh: a sign-out may have dropped it meanwhile, and a newer one may be in flight.
        defer { if refreshTask == task { refreshTask = nil } }
        return try await task.value
    }

    private static func outcome(for error: Error) -> Outcome {
        if error is CancellationError { return .cancelled }
        if error as? AuthSessionError == .noSession { return .noSession }
        switch error as? BootstrapError {
        case .rejected: return .rejected
        case .serverRejected: return .serverRejected
        case .refused: return .requestRefused
        default: return .unavailable
        }
    }

    // MARK: The saved session

    /// Whether tokens are saved.
    func hasSavedSession() async throws -> Bool { try await sessions.load() != nil }

    /// The account the server last confirmed for the saved session.
    func savedAccountID() async throws -> String? { try await sessions.loadAccountID() }

    /// Forgets the tokens and the account binding. Any refresh in flight then saves nothing and ends as `.noSession`, and
    /// no later caller joins it: a refresh a timed-out server logout left hanging must not answer the next sign-in.
    func clear() async throws {
        _ = clears.next()
        refreshTask = nil
        try await sessions.clear()
    }

    // MARK: Server logout (ISA-44)

    /// How `endServerSession()` ended. Only tests read it; a sign-out goes on the same way whatever it is.
    enum ServerLogoutResult: Equatable {
        /// The server answered 200.
        case done
        /// No logout client, or no saved session to log out with.
        case skipped
        /// Offline, a server error, a refused token or refresh, or the installation ID couldn't be read.
        case failed
        /// No answer within the timeout. The request is cancelled; the server may still finish it.
        case timedOut
    }

    /// Best effort: asks the server to sign this installation out and revoke the WorkOS session, while the tokens are
    /// still saved. A 401 refreshes once and retries, as any authorized request does. Never throws, and returns within
    /// `serverLogoutTimeout` even if the request hangs and ignores cancellation, so a sign-out never waits longer.
    @discardableResult
    func endServerSession() async -> ServerLogoutResult {
        guard let serverLogout else { return .skipped }
        // Bound to the session being signed out: a logout still out after the timeout must never refresh or retry with
        // whatever session is saved by the time its 401 comes back (a new sign-in's), or it would end that one instead.
        let session = clears.current
        let work = Task { @MainActor [installations, sessions] () -> ServerLogoutResult in
            do {
                let installationID = try await installations.installationID()
                guard let tokens = try await sessions.load() else { return .skipped }
                try await self.withRefreshOnUnauthorized(tokens, isCurrent: { session.isCurrent && !Task.isCancelled }) { accessToken in
                    try await serverLogout.logOut(accessToken: accessToken, installationID: installationID)
                }
                return .done
            } catch AuthSessionError.noSession {
                return .skipped
            } catch {
                return .failed
            }
        }
        return await Self.result(of: work, within: serverLogoutTimeout, sleep: serverLogoutSleep)
    }

    /// The work's result, or `.timedOut` once `sleep(limit)` returns, whichever comes first. Neither side waits for the
    /// other: a timed-out work is cancelled and left to finish on its own.
    private static func result(of work: Task<ServerLogoutResult, Never>, within limit: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) async -> ServerLogoutResult {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let timer = Task { @MainActor in
                try? await sleep(limit)
                guard !Task.isCancelled else { return }
                work.cancel()
                once.resume(.timedOut)
            }
            Task { @MainActor in
                let result = await work.value
                timer.cancel()
                once.resume(result)
            }
        }
    }

    /// Resumes its continuation the first time only.
    private final class ResumeOnce {
        private var continuation: CheckedContinuation<ServerLogoutResult, Never>?
        init(_ continuation: CheckedContinuation<ServerLogoutResult, Never>) { self.continuation = continuation }
        func resume(_ result: ServerLogoutResult) {
            continuation?.resume(returning: result)
            continuation = nil
        }
    }
}
