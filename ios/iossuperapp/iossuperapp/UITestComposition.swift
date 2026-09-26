#if DEBUG
import Foundation

@MainActor enum UITestComposition {
    static func makeCoordinator() -> RootCoordinator {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-ui-\(UUID().uuidString)", isDirectory: true)
        return RootCoordinator(
            auth: FixtureAuth(),
            sessions: FixtureSessions(),
            installations: FixtureInstallation(),
            bootstrap: FixtureBootstrap(),
            setup: LocalAccountSetupService(rootURL: root, credentialStore: FixturePINCredentials())
        )
    }
}

@MainActor private struct FixtureAuth: AuthProvider {
    func signIn() async throws -> AuthTokens { AuthTokens(accessToken: "ui-test-access", refreshToken: "ui-test-refresh") }
    func refresh(_ token: String) async throws -> AuthTokens { try await signIn() }
}

@MainActor private final class FixtureSessions: SessionStore {
    private var tokens: AuthTokens?
    func save(_ tokens: AuthTokens) async throws { self.tokens = tokens }
    func load() async throws -> AuthTokens? { tokens }
}

@MainActor private struct FixtureInstallation: InstallationStore {
    func installationID() async throws -> String { "01ARZ3NDEKTSV4RRFFQ69G5FAV" }
}

@MainActor private struct FixtureBootstrap: BootstrapClient {
    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity {
        BootstrapIdentity(accountID: "ui-test-user", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    }
}

private nonisolated final class FixturePINCredentials: PINCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String: PINCredential] = [:]

    func load(workspaceID: String) throws -> PINCredential? {
        lock.lock()
        defer { lock.unlock() }
        return stored[workspaceID]
    }

    func add(_ credential: PINCredential) throws {
        lock.lock()
        defer { lock.unlock() }
        guard stored[credential.workspaceID] == nil else { throw LocalSetupError.credentialAlreadyExists }
        stored[credential.workspaceID] = credential
    }
}
#endif
