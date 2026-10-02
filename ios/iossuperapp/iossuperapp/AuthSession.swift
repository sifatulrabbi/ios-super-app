import Foundation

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
    /// The refresh in flight. Every caller that meets a 401 meanwhile waits for it, so one refresh token is spent once.
    private var refreshTask: Task<AuthTokens, Error>?
    /// Bumped by every `clear()`, before the store is cleared, so a refresh that started earlier knows not to save.
    private var clearGeneration = 0

    init(auth: AuthProvider, sessions: SessionStore, installations: InstallationStore, bootstrap: BootstrapClient) {
        self.auth = auth
        self.sessions = sessions
        self.installations = installations
        self.bootstrap = bootstrap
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

    private func withRefreshOnUnauthorized<T>(_ tokens: AuthTokens, _ request: (String) async throws -> T) async throws -> T {
        do {
            return try await request(tokens.accessToken)
        } catch ServerAuthError.unauthorized {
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
        let clearsAtStart = clearGeneration
        let task = Task { @MainActor [auth, sessions] in
            let rotated = try await auth.refresh(refreshToken)
            // Signed out while the refresh was out: saving now would bring back the session the person just ended.
            guard self.clearGeneration == clearsAtStart else { throw AuthSessionError.noSession }
            try await sessions.save(rotated)
            return rotated
        }
        refreshTask = task
        defer { refreshTask = nil }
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

    /// Forgets the tokens and the account binding. Any refresh in flight then saves nothing and ends as `.noSession`.
    func clear() async throws {
        clearGeneration += 1
        try await sessions.clear()
    }
}
