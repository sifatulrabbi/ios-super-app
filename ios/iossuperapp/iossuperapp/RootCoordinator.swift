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
    enum PINPhase: Equatable { case create, confirm }

    enum State: Equatable {
        case signedOut
        case authenticating
        case bootstrapping
        case pinCreation(workspaceID: String, phase: PINPhase, message: String?)
        case savingPIN
        case home(workspaceID: String)
        case existingPINRequired(workspaceID: String)
        case localSetupError
        case recoverableError
        case signInRequired
        case serverRejected
    }

    private(set) var state: State = .signedOut
    private let auth: AuthProvider
    private let sessions: SessionStore
    private let installations: InstallationStore
    private let bootstrap: BootstrapClient
    private let setup: any LocalSetupServicing
    private var refreshTask: Task<AuthTokens, Error>?
    private var operationGeneration = 0
    private var activeAccountID: String?
    private var firstPIN: String?

    init(auth: AuthProvider, sessions: SessionStore, installations: InstallationStore, bootstrap: BootstrapClient, setup: any LocalSetupServicing) {
        self.auth = auth
        self.sessions = sessions
        self.installations = installations
        self.bootstrap = bootstrap
        self.setup = setup
    }

    func signIn() async {
        let operation = nextOperation()
        firstPIN = nil
        state = .authenticating
        do {
            let tokens = try await auth.signIn()
            guard operation == operationGeneration else { return }
            try await sessions.save(tokens)
            try await bootstrapSession(tokens, operation: operation)
        } catch {
            if operation == operationGeneration {
                state = error is CancellationError ? .signedOut : failureState(for: error)
            }
        }
    }

    func restore() async {
        await retryBootstrap()
    }

    func retryBootstrap() async {
        let operation = nextOperation()
        firstPIN = nil
        do {
            guard let tokens = try await sessions.load() else {
                if operation == operationGeneration { state = .signedOut }
                return
            }
            try await bootstrapSession(tokens, operation: operation)
        } catch {
            if operation == operationGeneration { state = failureState(for: error) }
        }
    }

    func submitPIN(_ pin: String) async {
        guard case let .pinCreation(workspaceID, phase, _) = state else { return }
        guard PINInput.isValid(pin) else {
            state = .pinCreation(workspaceID: workspaceID, phase: phase, message: "Enter exactly six digits.")
            return
        }
        if phase == .create {
            firstPIN = pin
            state = .pinCreation(workspaceID: workspaceID, phase: .confirm, message: nil)
            return
        }
        guard firstPIN == pin else {
            state = .pinCreation(workspaceID: workspaceID, phase: .confirm, message: "PINs did not match. Try again.")
            return
        }
        guard let accountID = activeAccountID else { state = .localSetupError; return }
        let operation = nextOperation()
        state = .savingPIN
        defer { firstPIN = nil }
        do {
            try await setup.createPIN(accountID: accountID, workspaceID: workspaceID, pin: pin)
            if operation == operationGeneration { state = .home(workspaceID: workspaceID) }
        } catch {
            guard operation == operationGeneration else { return }
            if let setupError = error as? LocalSetupError, setupError == .credentialAlreadyExists {
                state = .existingPINRequired(workspaceID: workspaceID)
            } else {
                state = .localSetupError
            }
        }
    }

    private func nextOperation() -> Int {
        operationGeneration += 1
        return operationGeneration
    }

    private func bootstrapSession(_ tokens: AuthTokens, operation: Int) async throws {
        let installationID = try await installations.installationID()
        guard operation == operationGeneration else { return }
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
        guard operation == operationGeneration else { return }
        activeAccountID = identity.accountID
        do {
            let result = try await setup.prepare(accountID: identity.accountID)
            guard operation == operationGeneration else { return }
            switch result {
            case .needsPIN(let workspaceID):
                state = .pinCreation(workspaceID: workspaceID, phase: .create, message: nil)
            case .existingPINRequired(let workspaceID):
                state = .existingPINRequired(workspaceID: workspaceID)
            }
        } catch {
            if operation == operationGeneration { state = .localSetupError }
        }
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
