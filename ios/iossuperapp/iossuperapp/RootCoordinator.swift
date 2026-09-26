import Foundation
import Observation

struct AuthTokens: Codable, Equatable {
    let accessToken: String
    let refreshToken: String
}

struct BootstrapIdentity: Equatable {
    let accountID: String
    let deviceID: String
}

@MainActor protocol AuthProvider {
    func signIn() async throws -> AuthTokens
    func refresh(_ token: String) async throws -> AuthTokens
}

@MainActor protocol SessionStore {
    func save(_ tokens: AuthTokens) async throws
    func load() async throws -> AuthTokens?
}

@MainActor protocol InstallationStore {
    func installationID() async throws -> String
}

@MainActor protocol BootstrapClient {
    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity
}

@MainActor @Observable final class RootCoordinator {
    enum State: Equatable {
        case signedOut
        case authenticating
        case bootstrapping
        case authenticatedSetup(accountID: String, deviceID: String)
        case recoverableError
        case signInRequired
        case serverRejected
    }

    private(set) var state: State = .signedOut
    private let auth: AuthProvider
    private let sessions: SessionStore
    private let installations: InstallationStore
    private let bootstrap: BootstrapClient
    private var refreshTask: Task<AuthTokens, Error>?

    init(auth: AuthProvider, sessions: SessionStore, installations: InstallationStore, bootstrap: BootstrapClient) {
        self.auth = auth
        self.sessions = sessions
        self.installations = installations
        self.bootstrap = bootstrap
    }

    func signIn() async {
        state = .authenticating
        do {
            let tokens = try await auth.signIn()
            try await sessions.save(tokens)
            try await bootstrapSession(tokens)
        } catch {
            state = error is CancellationError ? .signedOut : failureState(for: error)
        }
    }

    func restore() async {
        await retryBootstrap()
    }

    func retryBootstrap() async {
        do {
            guard let tokens = try await sessions.load() else {
                state = .signedOut
                return
            }
            try await bootstrapSession(tokens)
        } catch {
            state = failureState(for: error)
        }
    }

    private func bootstrapSession(_ tokens: AuthTokens) async throws {
        let installationID = try await installations.installationID()
        state = .bootstrapping
        let identity: BootstrapIdentity
        do {
            identity = try await bootstrap.bootstrap(accessToken: tokens.accessToken, installationID: installationID)
        } catch BootstrapError.unauthorized {
            let rotated: AuthTokens
            if let current = try await sessions.load(), current != tokens {
                rotated = current
            } else {
                do {
                    rotated = try await refreshSession(using: tokens.refreshToken)
                } catch BootstrapError.unauthorized {
                    throw BootstrapError.rejected
                }
            }
            do {
                identity = try await bootstrap.bootstrap(accessToken: rotated.accessToken, installationID: installationID)
            } catch BootstrapError.unauthorized {
                throw BootstrapError.serverRejected
            }
        }
        state = .authenticatedSetup(accountID: identity.accountID, deviceID: identity.deviceID)
    }

    private func refreshSession(using refreshToken: String) async throws -> AuthTokens {
        if let refreshTask { return try await refreshTask.value }
        let task = Task { @MainActor [auth, sessions] in
            let rotated = try await auth.refresh(refreshToken)
            try await sessions.save(rotated)
            return rotated
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    private func failureState(for error: Error) -> State {
        if let bootstrapError = error as? BootstrapError, bootstrapError == .rejected {
            return .signInRequired
        }
        if let bootstrapError = error as? BootstrapError, bootstrapError == .serverRejected {
            return .serverRejected
        }
        return .recoverableError
    }
}

enum BootstrapError: Error { case unauthorized, rejected, unavailable, serverRejected }
