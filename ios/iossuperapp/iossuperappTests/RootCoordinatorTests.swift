import Foundation
import Testing
@testable import iossuperapp

@MainActor
struct RootCoordinatorTests {
    @Test func confirmedPINPersistsWorkspaceAndRestoredCoordinatorStaysLocked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa15-root-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
        let credentials = RootTestPINCredentials()
        let setup = LocalAccountSetupService(
            rootURL: root,
            credentialStore: credentials,
            pinHasher: RootTestPINHasher(),
            makeWorkspaceID: { workspaceID },
            nowMilliseconds: { 1_800_000_000_000 }
        )
        let sessions = StubSessions()
        let coordinator = RootCoordinator(
            auth: StubAuth(), sessions: sessions, installations: StubInstallations(),
            bootstrap: StubBootstrap(), setup: setup
        )

        await coordinator.signIn()
        await coordinator.submitPIN("004286")
        await coordinator.submitPIN("004286")

        #expect(coordinator.state == .home(workspaceID: workspaceID))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("global.sqlite").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Accounts/\(workspaceID)/shell.sqlite").path))
        #expect(try credentials.load(workspaceID: workspaceID)?.workspaceID == workspaceID)

        let restartedSetup = LocalAccountSetupService(rootURL: root, credentialStore: credentials)
        let restartedCoordinator = RootCoordinator(
            auth: StubAuth(), sessions: sessions, installations: StubInstallations(),
            bootstrap: StubBootstrap(), setup: restartedSetup
        )

        await restartedCoordinator.restore()

        #expect(restartedCoordinator.state == .existingPINRequired(workspaceID: workspaceID))
    }

    @Test func mismatchedPINCannotOpenHomeButConfirmedPINCan() async {
        let setup = StubLocalSetup()
        let coordinator = RootCoordinator(
            auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(),
            bootstrap: StubBootstrap(), setup: setup
        )

        await coordinator.signIn()
        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .create, message: nil))
        await coordinator.submitPIN("004286")
        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .confirm, message: nil))
        await coordinator.submitPIN("004287")
        #expect(coordinator.state != .home(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        #expect(await setup.createCount == 0)
        await coordinator.submitPIN("004286")
        #expect(coordinator.state == .home(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        #expect(await setup.createCount == 1)
    }

    @Test func existingCredentialNeverOpensHomeOnRestore() async {
        let setup = StubLocalSetup()
        await setup.setStatus(.existingPINRequired(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        let coordinator = RootCoordinator(
            auth: StubAuth(), sessions: sessions, installations: StubInstallations(),
            bootstrap: StubBootstrap(), setup: setup
        )

        await coordinator.restore()

        #expect(coordinator.state == .existingPINRequired(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
    }

    @Test func doubleSubmitAndStalePINCompletionCannotBypassNewerFlow() async {
        let setup = StubLocalSetup()
        await setup.setSuspendCreate(true)
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup)
        await coordinator.signIn()
        await coordinator.submitPIN("004286")

        let first = Task { await coordinator.submitPIN("004286") }
        await setup.waitForCreateStart()
        await coordinator.submitPIN("004286")
        #expect(await setup.createCount == 1)
        #expect(coordinator.state == .savingPIN)

        await coordinator.retryBootstrap()
        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .create, message: nil))
        await setup.releaseCreate()
        await first.value
        #expect(coordinator.state != .home(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
    }

    @Test func malformedPINNeverStartsConfirmation() async {
        let setup = StubLocalSetup()
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup)
        await coordinator.signIn()
        for pin in ["12345", "1234567", "12345a", "１２３４５６"] {
            await coordinator.submitPIN(pin)
            #expect(coordinator.state != .home(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
            #expect(await setup.createCount == 0)
        }
    }

    @Test func signInReachesSetupOnlyAfterBootstrap() async {
        let auth = StubAuth()
        let sessions = StubSessions()
        let installations = StubInstallations()
        let bootstrap = StubBootstrap()
        let coordinator = RootCoordinator(
            auth: auth,
            sessions: sessions,
            installations: installations,
            bootstrap: bootstrap,
            setup: StubLocalSetup()
        )

        await coordinator.signIn()

        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .create, message: nil))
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
            bootstrap: bootstrap,
            setup: StubLocalSetup()
        )

        await coordinator.signIn()
        #expect(coordinator.state == .recoverableError)

        await coordinator.retryBootstrap()
        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .create, message: nil))
        #expect(auth.signInCount == 1)
        #expect(bootstrap.requestCount == 2)
    }

    @Test func expiredAccessTokenRotatesAndBootstrapsWithNewToken() async {
        let auth = StubAuth()
        let sessions = StubSessions()
        let bootstrap = StubBootstrap()
        bootstrap.rejectNextAsUnauthorized = true
        let coordinator = RootCoordinator(auth: auth, sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap, setup: StubLocalSetup())

        await coordinator.signIn()

        #expect(auth.refreshCount == 1)
        #expect(sessions.saved == AuthTokens(accessToken: "new-access", refreshToken: "new-refresh"))
        #expect(bootstrap.receivedAccessToken == "new-access")
        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .create, message: nil))
    }

    @Test func cancelledSignInLeavesSignedOut() async {
        let auth = StubAuth()
        auth.cancelNext = true
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: StubLocalSetup())

        await coordinator.signIn()

        #expect(coordinator.state == .signedOut)
    }

    @Test func rejectedRefreshRequiresNewSignIn() async {
        let auth = StubAuth()
        auth.rejectRefresh = true
        let bootstrap = StubBootstrap()
        bootstrap.rejectNextAsUnauthorized = true
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap, setup: StubLocalSetup())

        await coordinator.signIn()

        #expect(coordinator.state == .signInRequired)
        #expect(bootstrap.requestCount == 1)
    }

    @Test func freshWorkOSTokenRejectedByServerIsNotShownAsNetworkFailure() async {
        let auth = StubAuth()
        let bootstrap = StubBootstrap()
        bootstrap.unauthorizedResponses = 2
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap, setup: StubLocalSetup())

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
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap, setup: StubLocalSetup())

        await coordinator.signIn()
        #expect(coordinator.state == .recoverableError)

        await coordinator.retryBootstrap()
        #expect(auth.signInCount == 1)
        #expect(auth.refreshCount == 2)
        #expect(bootstrap.requestCount == 3)
        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .create, message: nil))
    }

    @Test func overlappingBootstrapRetriesShareOneRefreshRotation() async {
        let auth = StubAuth()
        auth.suspendRefresh = true
        let bootstrap = StubBootstrap()
        bootstrap.unauthorizedResponses = 2
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap, setup: StubLocalSetup())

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
        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .create, message: nil))
    }

    @Test func delayedBootstrapRejectionReusesTheRotatedSession() async {
        let auth = StubAuth()
        auth.suspendRefresh = true
        auth.rejectRefreshOnCall = 2
        let bootstrap = StubBootstrap()
        bootstrap.unauthorizedResponses = 2
        bootstrap.suspendedRequestNumber = 2
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap, setup: StubLocalSetup())

        let signIn = Task { await coordinator.signIn() }
        await auth.waitForRefreshCount(1)
        let retry = Task { await coordinator.retryBootstrap() }
        await bootstrap.waitForSuspendedRequest()

        auth.suspendRefresh = false
        auth.releaseRefreshes()
        await signIn.value
        #expect(coordinator.state == .bootstrapping)

        bootstrap.releaseSuspendedRequest()
        await retry.value
        #expect(auth.refreshCount == 1)
        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .create, message: nil))
    }
}

private nonisolated struct RootTestPINHasher: PINHashing {
    func create(pin: String, workspaceID: String, createdAtMilliseconds: Int64) throws -> PINCredential {
        guard PINInput.isValid(pin) else { throw LocalSetupError.invalidPIN }
        return PINCredential(
            version: 1,
            workspaceID: workspaceID,
            salt: Data(repeating: 0x41, count: 32),
            rounds: PBKDF2PINHasher.minimumRounds,
            derivedVerifier: Data(repeating: 0x42, count: 32),
            createdAtMilliseconds: createdAtMilliseconds
        )
    }

    func matches(pin: String, credential: PINCredential) throws -> Bool {
        PINInput.isValid(pin) && credential.isWellFormed
    }
}

private final class RootTestPINCredentials: PINCredentialStoring, @unchecked Sendable {
    private var values: [String: PINCredential] = [:]

    func load(workspaceID: String) throws -> PINCredential? {
        values[workspaceID]
    }

    func add(_ credential: PINCredential) throws {
        guard values[credential.workspaceID] == nil else { throw LocalSetupError.credentialAlreadyExists }
        values[credential.workspaceID] = credential
    }
}

private actor StubLocalSetup: LocalSetupServicing {
    var status: LocalSetupStatus = .needsPIN(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    var createCount = 0
    private var suspendCreate = false
    private var createGate: CheckedContinuation<Void, Never>?
    private var createStartedWaiter: CheckedContinuation<Void, Never>?

    func setStatus(_ status: LocalSetupStatus) { self.status = status }
    func setSuspendCreate(_ value: Bool) { suspendCreate = value }
    func waitForCreateStart() async {
        if createGate != nil { return }
        await withCheckedContinuation { createStartedWaiter = $0 }
    }
    func releaseCreate() {
        createGate?.resume()
        createGate = nil
    }
    func prepare(accountID: String) async throws -> LocalSetupStatus { status }
    func createPIN(accountID: String, workspaceID: String, pin: String) async throws {
        createCount += 1
        if suspendCreate {
            await withCheckedContinuation { continuation in
                createGate = continuation
                createStartedWaiter?.resume()
                createStartedWaiter = nil
            }
        }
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
