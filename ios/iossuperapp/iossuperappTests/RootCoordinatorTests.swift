import Foundation
import SwiftUI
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
        let restartedBootstrap = StubBootstrap()
        let restartedCoordinator = RootCoordinator(
            auth: StubAuth(), sessions: sessions, installations: StubInstallations(),
            bootstrap: restartedBootstrap, setup: restartedSetup
        )
        await restartedCoordinator.restore()

        #expect(restartedCoordinator.state == .locked(workspaceID: workspaceID, feedback: nil))
        #expect(restartedBootstrap.requestCount == 0)
    }

    /// ISA-88: a mismatch used to keep the first PIN and stay on Confirm, so only that PIN could ever be confirmed. Now
    /// it starts over at Create, so a new PIN typed twice is the one saved.
    @Test func mismatchedPINStartsOverAndANewPINTypedTwiceIsSaved() async {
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
        #expect(coordinator.state == .pinCreation(
            workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .create, message: "PINs did not match. Create your PIN again."
        ))
        #expect(await setup.createCount == 0)

        // The first PIN is forgotten: typed now, it's a new first entry, not a confirmation.
        await coordinator.submitPIN("004286")
        #expect(coordinator.state == .pinCreation(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .confirm, message: nil))
        #expect(await setup.createCount == 0)

        // Typo again, then a new PIN typed twice.
        await coordinator.submitPIN("004287")
        await coordinator.submitPIN("135790")
        await coordinator.submitPIN("135790")
        #expect(coordinator.state == .home(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        #expect(await setup.createCount == 1)
        #expect(await setup.lastCreatedPIN == "135790")
        #expect(await setup.openCount == 1)
    }

    /// ISA-88's edge: only a real mismatch starts over. An entry that isn't six digits on Confirm is a typing slip, not a
    /// second PIN, so it stays on Confirm with the first PIN kept, as Forgot PIN does.
    @Test func malformedConfirmEntryKeepsTheFirstPINAndStaysOnConfirm() async {
        let setup = StubLocalSetup()
        let coordinator = RootCoordinator(
            auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(),
            bootstrap: StubBootstrap(), setup: setup
        )

        await coordinator.signIn()
        await coordinator.submitPIN("004286")
        await coordinator.submitPIN("0042")
        #expect(coordinator.state == .pinCreation(
            workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", phase: .confirm, message: "Enter exactly six digits."
        ))
        await coordinator.submitPIN("004286")
        #expect(coordinator.state == .home(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        #expect(await setup.createCount == 1)
        #expect(await setup.lastCreatedPIN == "004286")
    }

    @Test func reLoginToAnAccountWithAPINShowsThePINGateNotHome() async {
        let setup = StubLocalSetup()
        await setup.setStatus(.existingPINRequired(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        let coordinator = RootCoordinator(
            auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(),
            bootstrap: StubBootstrap(), setup: setup
        )

        await coordinator.signIn()

        #expect(coordinator.state == .locked(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", feedback: nil))
        #expect(await setup.openCount == 0)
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

    /// Regression (ISA-35 review): a sign-in superseded while the server's account binding was being saved named the
    /// open account anyway, so Settings could label a later screen with an account that never opened.
    @Test(.timeLimit(.minutes(1))) func signInSupersededWhileSavingTheBindingDoesNotNameTheAccount() async {
        let auth = StubAuth()
        let sessions = StubSessions()
        sessions.suspendAccountSave = "user_server"
        let bootstrap = StubBootstrap()
        bootstrap.email = "server@example.com"
        let coordinator = RootCoordinator(auth: auth, sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap, setup: StubLocalSetup())

        let first = Task { await coordinator.signIn() }
        await sessions.waitForSuspendedAccountSave()
        // A second sign-in the person backs out of supersedes the first.
        auth.cancelNext = true
        await coordinator.signIn()
        #expect(coordinator.state == .signedOut)

        sessions.releaseAccountSave()
        await first.value

        #expect(coordinator.state == .signedOut)
        #expect(coordinator.signedInLabel == "this account")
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

// MARK: - Cold launch PIN gate (ISA-16)

extension RootCoordinatorTests {
    private static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    private static let remembered = RememberedAccount(accountID: "user_server", workspaceID: workspaceID)

    private func rememberedCoordinator(setup: StubLocalSetup, bootstrap: StubBootstrap? = nil, modules: ModuleStartSpy? = nil, clock: TestClock? = nil) async -> RootCoordinator {
        await setup.setRemembered(Self.remembered)
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"
        var now: () -> Date = Date.init
        if let clock { now = { clock.now } }
        return RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap ?? StubBootstrap(), setup: setup, modules: modules ?? ModuleStartSpy(setup: setup), now: now)
    }

    // MARK: Signing out

    @Test func keepDataSignOutStopsModulesForgetsTheSessionAndKeepsTheAccount() async {
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: TestClock(), modules: modules, setup: setup)
        await setup.setAccounts([RememberedAccountSummary(accountID: "user_server", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)])

        await coordinator.signOut(eraseData: false)

        #expect(coordinator.state == .signedOut)
        #expect(modules.stops == 1)
        #expect(modules.signedOut.map(\.workspaceID) == [Self.workspaceID])
        #expect(modules.signedOut.map(\.erased) == [false])
        #expect(await setup.erased.isEmpty, "The workspace and PIN stay")
        #expect(modules.cleanups.isEmpty, "Keeping the data keeps the modules' external data too")
        #expect(coordinator.rememberedAccounts.map(\.workspaceID) == [Self.workspaceID], "It is offered in the picker")
    }

    @Test func signingInAgainAfterKeepingDataAsksForTheExistingPIN() async {
        let setup = StubLocalSetup()
        let bootstrap = StubBootstrap()
        await setup.setRemembered(Self.remembered)
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap, setup: setup, modules: ModuleStartSpy(setup: nil))
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")
        await coordinator.signOut(eraseData: false)
        #expect(sessions.saved == nil)
        #expect(sessions.accountID == nil)
        await setup.setStatus(.existingPINRequired(workspaceID: Self.workspaceID))

        await coordinator.signIn()

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
    }

    @Test func eraseSignOutRemovesOnlyThatAccountAndItsLogAndAlerts() async {
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: TestClock(), modules: modules, setup: setup)

        await coordinator.signOut(eraseData: true)

        #expect(coordinator.state == .signedOut)
        #expect(await setup.erased == [Self.workspaceID])
        // Alerts go before the session is cleared; the log is purged only once the erase succeeded.
        #expect(modules.signedOut.map(\.erased) == [false, true])
    }

    /// ISA-33: erasing also removes what modules keep outside the account's folder. The cleanups run after the session
    /// is gone and the modules have stopped, and before the folder goes, so a crash partway leaves the account in place
    /// and erasing it again runs them again. After the folder's rename, nothing on the next launch would know to run them.
    @Test func eraseSignOutCleansUpModulesExternalDataOnceAfterTheSessionEndsAndBeforeTheFolderGoes() async {
        let setup = StubLocalSetup()
        await setup.setRemembered(Self.remembered)
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: modules)
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")
        var seen: (stops: Int, sessionSaved: Bool, erased: [String])?
        modules.onCleanup = { [modules] in seen = (modules.stops, sessions.saved != nil, await setup.erased) }

        await coordinator.signOut(eraseData: true)

        #expect(modules.cleanups.map(\.accountID) == ["user_server"])
        #expect(modules.cleanups.map(\.workspaceID) == [Self.workspaceID])
        #expect(seen?.stops == 1, "The modules had stopped")
        #expect(seen?.sessionSaved == false, "The session was already gone")
        #expect(seen?.erased == [], "The account's folder was still there")
        #expect(await setup.erased == [Self.workspaceID])
    }

    /// The cleanups ran but the folder couldn't go: the account stays, and erasing it again runs them again, which is why
    /// they must be idempotent.
    @Test func aFailedEraseAfterTheCleanupsKeepsTheAccountForAnotherTry() async {
        let setup = StubLocalSetup()
        await setup.setEraseError(.damagedWorkspace)
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: TestClock(), modules: modules, setup: setup)

        await coordinator.signOut(eraseData: true)

        #expect(modules.cleanups.count == 1)
        #expect(await setup.erased.isEmpty)
        #expect(coordinator.state == .localSetupError)
    }

    @Test func thePickersXCleansUpOnlyThatAccountsExternalDataBeforeErasingIt() async throws {
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        let first = RememberedAccountSummary(accountID: "user_one", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)
        let second = RememberedAccountSummary(accountID: "user_two", workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ", createdAtMilliseconds: 2)
        await setup.setAccounts([first, second])
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: modules)
        var erasedAtCleanup: [String]?
        modules.onCleanup = { erasedAtCleanup = await setup.erased }

        try await coordinator.eraseRememberedAccount(first)

        #expect(modules.cleanups.map(\.accountID) == ["user_one"])
        #expect(modules.cleanups.map(\.workspaceID) == [Self.workspaceID])
        #expect(erasedAtCleanup == [], "Before the folder goes")
        #expect(modules.stops == 0, "No workspace is open to stop")
    }

    /// From the ISA-33 review: the cleanups can take up to the host's limit while the screen still shows the picker, so
    /// the same row could be tapped to sign in, or erased again, mid-erase.
    @Test func whileThePickersXIsErasingTheRowIgnoresASignInAndAnotherErase() async throws {
        let setup = StubLocalSetup()
        let auth = StubAuth()
        let modules = ModuleStartSpy(setup: nil)
        let first = RememberedAccountSummary(accountID: "user_one", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)
        let second = RememberedAccountSummary(accountID: "user_two", workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ", createdAtMilliseconds: 2)
        await setup.setAccounts([first, second])
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: modules)
        var held: CheckedContinuation<Void, Never>?
        modules.onCleanup = { await withCheckedContinuation { held = $0 } }

        let erasing = Task { try await coordinator.eraseRememberedAccount(first) }
        while held == nil { await Task.yield() }
        #expect(coordinator.erasingAccountID == "user_one")

        try await coordinator.eraseRememberedAccount(first)
        try await coordinator.eraseRememberedAccount(second)
        await coordinator.signIn(expecting: first)

        #expect(auth.signInCount == 0, "The erasing row's sign-in is ignored")
        #expect(coordinator.state == .signedOut)
        #expect(modules.cleanups.map(\.accountID) == ["user_one"], "No second erase started")
        held?.resume()
        try await erasing.value
        #expect(coordinator.erasingAccountID == nil)
        #expect(await setup.erased == [Self.workspaceID])
        await coordinator.signIn(expecting: second)
        #expect(auth.signInCount == 1, "Other rows sign in as usual once it ends")
    }

    /// From the ISA-33 review: WorkOS decides who signs in, so a plain sign-in or another row's could turn out to be the
    /// account being erased. Every sign-in waits for the erase to end.
    @Test func whileThePickersXIsErasingEverySignInIsIgnored() async throws {
        let setup = StubLocalSetup()
        let auth = StubAuth()
        let modules = ModuleStartSpy(setup: nil)
        let first = RememberedAccountSummary(accountID: "user_one", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)
        let second = RememberedAccountSummary(accountID: "user_two", workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ", createdAtMilliseconds: 2)
        await setup.setAccounts([first, second])
        let coordinator = RootCoordinator(auth: auth, sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: modules)
        var held: CheckedContinuation<Void, Never>?
        modules.onCleanup = { await withCheckedContinuation { held = $0 } }
        let erasing = Task { try await coordinator.eraseRememberedAccount(first) }
        while held == nil { await Task.yield() }

        await coordinator.signIn()
        await coordinator.signIn(expecting: second)

        #expect(auth.signInCount == 0)
        #expect(coordinator.state == .signedOut)
        held?.resume()
        try await erasing.value
        await coordinator.signIn()
        #expect(auth.signInCount == 1, "Signing in works again once the erase ends")
    }

    /// The guard ends even when the erase throws, so the row can be tried again.
    @Test func aFailedPickerEraseReleasesTheRow() async throws {
        let setup = StubLocalSetup()
        await setup.setEraseError(.damagedWorkspace)
        let account = RememberedAccountSummary(accountID: "user_one", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)
        await setup.setAccounts([account])
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: ModuleStartSpy(setup: nil))

        await #expect(throws: (any Error).self) { try await coordinator.eraseRememberedAccount(account) }

        #expect(coordinator.erasingAccountID == nil)
    }

    /// From the ISA-31 review: clearing the session last let a crash mid-erase reopen on a session the user had ended.
    @Test func aFailedEraseHasAlreadyEndedTheSessionSoARelaunchIsSignedOut() async {
        let setup = StubLocalSetup()
        await setup.setEraseError(.damagedWorkspace)
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: TestClock(), modules: modules, setup: setup)

        await coordinator.signOut(eraseData: true)

        #expect(coordinator.state == .localSetupError)
        #expect(coordinator.setupFailure?.code == "damaged_workspace")
        #expect(modules.signedOut.map(\.erased) == [false], "The log is kept when the account wasn't erased")
        await coordinator.restore()
        #expect(coordinator.state == .signedOut, "No session is left to reopen")
    }

    /// From the ISA-31 delta review: a failed clear was ignored and the erase went ahead, leaving a live session on an
    /// erased account.
    @Test func aSessionThatCannotBeClearedStopsTheEraseBeforeAnyDataGoes() async {
        let setup = StubLocalSetup()
        await setup.setRemembered(Self.remembered)
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: modules)
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")
        sessions.failClear = true

        await coordinator.signOut(eraseData: true)

        #expect(await setup.erased.isEmpty)
        #expect(coordinator.state == .localSetupError)
        #expect(modules.signedOut.map(\.erased) == [false], "Only the alerts went; the log is kept")
        #expect(modules.cleanups.isEmpty, "No module data goes either")
        #expect(sessions.saved != nil)
    }

    /// Keeping the data has the same rule: the app never says signed out while the session is still stored.
    @Test func aKeepDataSignOutWhoseSessionCannotBeClearedShowsTheProblem() async {
        let setup = StubLocalSetup()
        await setup.setRemembered(Self.remembered)
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"
        sessions.failClear = true
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: ModuleStartSpy(setup: nil))
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")

        await coordinator.signOut(eraseData: false)

        #expect(coordinator.state == .localSetupError)
        sessions.failClear = false
        await coordinator.restore()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil), "Starting over asks for the PIN")
    }

    /// From the ISA-31 reviews: a picker choice whose sign-in was cancelled must not judge a later, unrelated sign-in.
    @Test func aCancelledPickerChoiceNeverJudgesALaterSignIn() async {
        let auth = StubAuth()
        auth.cancelNext = true
        let setup = StubLocalSetup()
        await setup.setRemembered(Self.remembered)
        let sessions = StubSessions()
        let coordinator = RootCoordinator(auth: auth, sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: ModuleStartSpy(setup: nil))
        await coordinator.signIn(expecting: RememberedAccountSummary(accountID: "user_other", workspaceID: Self.workspaceID, createdAtMilliseconds: 1))
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"

        await coordinator.restore()

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(coordinator.accountMismatchNotice == nil)
    }

    @Test func thePickersXStopsWhenTheAccountsSessionCannotBeCleared() async {
        let setup = StubLocalSetup()
        let account = RememberedAccountSummary(accountID: "user_one", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)
        await setup.setAccounts([account])
        let sessions = StubSessions()
        sessions.accountID = "user_one"
        sessions.failClear = true
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: modules)

        await #expect(throws: (any Error).self) { try await coordinator.eraseRememberedAccount(account) }

        #expect(await setup.erased.isEmpty)
        #expect(modules.cleanups.isEmpty)
    }

    @Test func signingInAsADifferentAccountThanTheRowTappedSaysSo() async {
        let setup = StubLocalSetup()
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: ModuleStartSpy(setup: nil))

        await coordinator.signIn(expecting: RememberedAccountSummary(accountID: "user_other", workspaceID: Self.workspaceID, createdAtMilliseconds: 1))

        #expect(coordinator.accountMismatchNotice != nil)
    }

    @Test func thePickersXErasesOneRememberedAccountWhileSignedOut() async throws {
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        let first = RememberedAccountSummary(accountID: "user_one", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)
        let second = RememberedAccountSummary(accountID: "user_two", workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ", createdAtMilliseconds: 2)
        await setup.setAccounts([first, second])
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: modules)
        await coordinator.loadRememberedAccounts()

        try await coordinator.eraseRememberedAccount(first)

        #expect(await setup.erased == [Self.workspaceID])
        #expect(coordinator.rememberedAccounts == [second])
        #expect(modules.signedOut.map(\.erased) == [true])
    }

    // MARK: Server logout (ISA-44)

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aChosenSignOutLogsOutOnTheServerOnceWhileTheSessionIsStillSaved(_ eraseData: Bool) async {
        let setup = StubLocalSetup()
        let sessions = StubSessions()
        let logout = RecordingServerLogout()
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: TestClock(), modules: ModuleStartSpy(setup: nil), setup: setup, sessions: sessions, serverLogout: logout)
        var sessionSavedDuringLogout: Bool?
        logout.onCall = { sessionSavedDuringLogout = sessions.saved != nil }

        await coordinator.signOut(eraseData: eraseData)

        #expect(logout.callCount == 1)
        #expect(logout.accessTokens == ["access"])
        #expect(logout.installationIDs == ["01ARZ3NDEKTSV4RRFFQ69G5FAV"])
        #expect(sessionSavedDuringLogout == true, "Before the session is cleared")
        #expect(coordinator.state == .signedOut)
        #expect(sessions.saved == nil)
        #expect(await setup.erased == (eraseData ? [Self.workspaceID] : []))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aFailingServerLogoutChangesNothingAboutTheSignOut(_ eraseData: Bool) async {
        let setup = StubLocalSetup()
        let sessions = StubSessions()
        let modules = ModuleStartSpy(setup: nil)
        let logout = RecordingServerLogout(.fail)
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: TestClock(), modules: modules, setup: setup, sessions: sessions, serverLogout: logout)

        await coordinator.signOut(eraseData: eraseData)

        #expect(logout.callCount == 1)
        #expect(coordinator.state == .signedOut)
        #expect(sessions.saved == nil && sessions.accountID == nil)
        #expect(modules.stops == 1)
        #expect(await setup.erased == (eraseData ? [Self.workspaceID] : []))
    }

    /// The timeout's timer is fired by hand (ISA-63) rather than measured against the wall clock, which a busy simulator
    /// can stretch; the time limit still catches a sign-out that never returns.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aHangingServerLogoutStillSignsOutWithinTheTimeout(_ eraseData: Bool) async {
        let setup = StubLocalSetup()
        let sessions = StubSessions()
        let logout = RecordingServerLogout(.hang)
        let timer = ManualLogoutTimer()
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: TestClock(), modules: ModuleStartSpy(setup: nil), setup: setup, sessions: sessions, serverLogout: logout, serverLogoutTimer: timer)

        let signingOut = Task { await coordinator.signOut(eraseData: eraseData) }
        while logout.callCount == 0 || timer.requested.isEmpty { await Task.yield() }
        #expect(sessions.saved != nil, "Still waiting on the logout")
        timer.fire()
        await signingOut.value

        #expect(timer.requested == [.seconds(3)])
        #expect(logout.callCount == 1)
        #expect(coordinator.state == .signedOut)
        #expect(sessions.saved == nil)
        #expect(await setup.erased == (eraseData ? [Self.workspaceID] : []))
        logout.releaseHung()
    }

    @Test(.timeLimit(.minutes(1))) func signingOutFromTheGateLogsOutOnTheServerToo() async {
        let logout = RecordingServerLogout()
        let setup = StubLocalSetup()
        await setup.setRemembered(Self.remembered)
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: ModuleStartSpy(setup: nil), serverLogout: logout)
        await coordinator.restore()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))

        await coordinator.signOut(eraseData: false)

        #expect(logout.callCount == 1)
        #expect(coordinator.state == .signedOut)
    }

    /// The picker's X runs while signed out: even a session left bound to that account is only cleared, never logged out.
    @Test(.timeLimit(.minutes(1))) func thePickersXNeverLogsOutOnTheServer() async throws {
        let setup = StubLocalSetup()
        let account = RememberedAccountSummary(accountID: "user_one", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)
        await setup.setAccounts([account])
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_one"
        let logout = RecordingServerLogout()
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: ModuleStartSpy(setup: nil), serverLogout: logout)
        await coordinator.loadRememberedAccounts()

        try await coordinator.eraseRememberedAccount(account)

        #expect(sessions.saved == nil, "The bound session was cleared")
        #expect(await setup.erased == [Self.workspaceID])
        #expect(logout.callCount == 0)
    }

    @Test func thePickerLabelShowsOnlyTheLastFourCharacters() {
        let account = RememberedAccountSummary(accountID: "user_01HZSECRET9XYZ", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)
        #expect(account.label == "Account ending 9XYZ")
    }

    // ISA-38: with two accounts, "Account ending XXXX" can't tell them apart; the email the server confirmed can.
    @Test func thePickerLabelShowsTheEmailWhenTheServerGaveOne() {
        let account = RememberedAccountSummary(accountID: "user_01HZSECRET9XYZ", workspaceID: Self.workspaceID, createdAtMilliseconds: 1, email: "one@example.com")
        #expect(account.label == "one@example.com")
        let blank = RememberedAccountSummary(accountID: "user_01HZSECRET9XYZ", workspaceID: Self.workspaceID, createdAtMilliseconds: 1, email: " ")
        #expect(blank.label == "Account ending 9XYZ", "A blank email falls back like a missing one")
    }

    @Test func signInHandsTheServerEmailToSetupAndSettingsNamesTheAccountByIt() async {
        let setup = StubLocalSetup()
        let bootstrap = StubBootstrap()
        bootstrap.email = "server@example.com"
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap, setup: setup, modules: ModuleStartSpy(setup: nil))

        await coordinator.signIn()

        #expect(await setup.preparedEmails == ["server@example.com"])
        #expect(coordinator.signedInLabel == "server@example.com")
    }

    @Test func signInWithoutAServerEmailKeepsTheFallbackLabel() async {
        let setup = StubLocalSetup()
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: ModuleStartSpy(setup: nil))

        await coordinator.signIn()

        #expect(await setup.preparedEmails == [nil])
        #expect(coordinator.signedInLabel == "Account ending rver")
    }

    @Test func signInWithoutAServerEmailNamesTheAccountByItsSavedEmail() async {
        let setup = StubLocalSetup()
        await setup.setAccounts([RememberedAccountSummary(accountID: "user_server", workspaceID: Self.workspaceID, createdAtMilliseconds: 1, email: "saved@example.com")])
        await setup.setStatus(.existingPINRequired(workspaceID: Self.workspaceID))
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: ModuleStartSpy(setup: nil))

        await coordinator.signIn()

        #expect(coordinator.signedInLabel == "saved@example.com")
        #expect(await setup.rememberedAccountsReads == 0, "The picker's list read (which finishes erasures) is not used for this")
    }

    @Test func coldLaunchNamesTheAccountByItsSavedEmailAndSignOutForgetsIt() async {
        let setup = StubLocalSetup()
        let coordinator = await rememberedCoordinator(setup: setup)
        await setup.setRemembered(RememberedAccount(accountID: "user_server", workspaceID: Self.workspaceID, email: "saved@example.com"))

        await coordinator.restore()
        #expect(coordinator.signedInLabel == "saved@example.com")
        await coordinator.signOut(eraseData: false)

        #expect(coordinator.signedInLabel == "this account")
    }

    // MARK: Auto-lock

    // `setup` is optional rather than defaulted: an actor built in a default argument made the compiler try to mark its
    // initializer nonisolated, and the whole test target failed to build.
    private func unlockedCoordinator(autoLock: AutoLock?, clock: TestClock, modules: ModuleStartSpy, setup given: StubLocalSetup? = nil, presentations: PresentationSpy? = nil, sessions givenSessions: StubSessions? = nil, bootstrap: StubBootstrap? = nil, auth: StubAuth? = nil, serverLogout: RecordingServerLogout? = nil, serverLogoutTimer: ManualLogoutTimer? = nil) async -> RootCoordinator {
        let setup = given ?? StubLocalSetup()
        await setup.setRemembered(Self.remembered)
        await setup.setStoredAutoLock(autoLock)
        let sessions = givenSessions ?? StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"
        let coordinator = RootCoordinator(auth: auth ?? StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap ?? StubBootstrap(), setup: setup, modules: modules, presentations: presentations, serverLogout: serverLogout, serverLogoutTimer: serverLogoutTimer, now: { clock.now })
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")
        return coordinator
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["immediate", "fiveMinutes", "thirtyMinutes", "oneHour"])
    func eachChoiceLocksAfterItsTimeAndNotBefore(_ name: String) async throws {
        let choice = try #require(AutoLock(rawValue: name))
        let seconds = try #require(choice.seconds)
        #expect(seconds == ["immediate": 0, "fiveMinutes": 300, "thirtyMinutes": 1_800, "oneHour": 3_600][name])
        let clock = TestClock()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: choice, clock: clock, modules: modules)
        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))

        if seconds > 0 {
            coordinator.didEnterBackground()
            clock.advance(seconds - 1)
            coordinator.willEnterForeground()
            #expect(coordinator.state == .home(workspaceID: Self.workspaceID), "Not yet")
        }
        coordinator.didEnterBackground()
        clock.advance(seconds)
        coordinator.willEnterForeground()

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(modules.stops == 0, "A lock keeps the modules running")
    }

    @Test func neverDoesNotLockWhileTheProcessLives() async {
        let clock = TestClock()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: clock, modules: modules)

        coordinator.didEnterBackground()
        clock.advance(7 * 24 * 3_600)
        coordinator.willEnterForeground()

        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(modules.stops == 0)
    }

    /// ISA-32: a lock hides the workspace but keeps it running (V1 spec), so unlocking returns to the same running
    /// workspace: the PIN is checked, but the workspace is neither reopened nor started again.
    @Test(.timeLimit(.minutes(1))) func anAutoLockKeepsTheModulesRunningAndUnlockReturnsToThem() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules, setup: setup)
        #expect(modules.startedWorkspaces.count == 1)

        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil), "Locked before anything awaits")
        #expect(modules.stops == 0)

        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(await setup.unlockRequests.count == 2, "The PIN is still checked")
        #expect(await setup.openCount == 1, "The shell database isn't reopened under running modules")
        #expect(modules.startedWorkspaces.count == 1)
        #expect(modules.stops == 0)
    }

    /// ISA-58: through the app's lifecycle router, a return past the auto-lock time locks in the same update, before any
    /// module hears of it, and the modules still hear both the background and the return: a lock only hides them.
    @Test(.timeLimit(.minutes(1))) func theLifecycleRouterLocksAtOnceAndTheModulesStillHearTheTrip() async {
        let clock = TestClock()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules)
        let calls = CallLog()
        let lifecycle = AppLifecycle(coordinator: coordinator, modules: RecordingModules(calls), notificationCenter: NotificationCenter())

        lifecycle.scenePhaseChanged(to: .background)
        await lifecycle.settled()
        lifecycle.scenePhaseChanged(to: .active)
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil), "Locked before anything awaits")
        #expect(!calls.entries.contains("modules.willEnterForeground"), "The lock came first")
        await lifecycle.settled()

        #expect(calls.entries == ["confirm", "modules.didEnterBackground", "modules.willEnterForeground"])
        #expect(modules.stops == 0, "A lock keeps the modules running")
    }

    /// ISA-58: with Never, the same trip leaves Home showing; the modules hear it the same way.
    @Test(.timeLimit(.minutes(1))) func theLifecycleRouterLeavesHomeUnderNeverAndTheModulesHearTheTrip() async {
        let clock = TestClock()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: clock, modules: modules)
        let calls = CallLog()
        let lifecycle = AppLifecycle(coordinator: coordinator, modules: RecordingModules(calls), notificationCenter: NotificationCenter())

        lifecycle.scenePhaseChanged(to: .background)
        clock.advance(3_600)
        lifecycle.scenePhaseChanged(to: .active)
        await lifecycle.settled()

        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(calls.entries == ["confirm", "modules.didEnterBackground", "modules.willEnterForeground"])
    }

    /// ISA-32: a lock that cancels a workspace open before any module was asked to start leaves nothing running, so the
    /// next unlock opens and starts the workspace in full.
    @Test(.timeLimit(.minutes(1))) func aLockWhileTheWorkspaceOpensIsFinishedByTheNextUnlock() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        await setup.setSuspendOpen(true)
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await rememberedCoordinator(setup: setup, modules: modules, clock: clock)
        await coordinator.restore()
        let unlocking = Task { await coordinator.submitUnlockPIN("004286") }
        await setup.waitForOpenStart()
        #expect(coordinator.state == .startingWorkspace(workspaceID: Self.workspaceID))

        coordinator.didEnterBackground()
        clock.advance(3_600)
        coordinator.willEnterForeground()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        await setup.releaseOpen()
        await unlocking.value
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil), "The cancelled open never reaches Home")
        #expect(modules.startedWorkspaces.isEmpty)

        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(await setup.openCount == 2)
        #expect(modules.startedWorkspaces == [Self.workspaceID])
    }

    /// ISA-32: once the host was asked to start, a lock doesn't undo it, so the next unlock goes straight back to Home
    /// instead of opening and starting the workspace a second time.
    @Test(.timeLimit(.minutes(1))) func aLockWhileModulesStartIsNotFollowedByASecondStart() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        modules.holdStarts = true
        let coordinator = await rememberedCoordinator(setup: setup, modules: modules, clock: clock)
        await coordinator.restore()
        let unlocking = Task { await coordinator.submitUnlockPIN("004286") }
        await modules.waitForStart()

        coordinator.didEnterBackground()
        clock.advance(3_600)
        coordinator.willEnterForeground()
        modules.releaseStarts()
        await unlocking.value
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))

        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(await setup.openCount == 1)
        #expect(modules.startedWorkspaces == [Self.workspaceID])
        #expect(modules.stops == 0)
    }

    /// ISA-32: the modules now run behind the gate, so "Use another account" there must stop them.
    @Test(.timeLimit(.minutes(1))) func signingOutFromTheGateAfterAnAutoLockStopsTheRunningModules() async {
        let clock = TestClock()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules)
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()

        await coordinator.signOut(eraseData: false)

        #expect(coordinator.state == .signedOut)
        #expect(modules.stops == 1)
        #expect(modules.signedOut.map(\.workspaceID) == [Self.workspaceID])
    }

    /// Wrong PINs and a lockout on the gate after an auto-lock leave the running modules alone; signing out from the
    /// locked-out gate still stops them.
    @Test(.timeLimit(.minutes(1))) func wrongPINsAndALockoutAfterAnAutoLockKeepTheModulesRunning() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules, setup: setup)
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        await setup.queueUnlockResults([.wrongPIN, .lockedOut(retryAfterMilliseconds: 30_000)])

        await coordinator.submitUnlockPIN("111111")
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .wrongPIN))
        await coordinator.submitUnlockPIN("111111")
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 30)))
        #expect(modules.stops == 0)

        await coordinator.signOut(eraseData: false)
        #expect(coordinator.state == .signedOut)
        #expect(modules.stops == 1)
    }

    /// After signing out stopped the modules, the same account signing in again in this process starts them again.
    @Test(.timeLimit(.minutes(1))) func signingInAgainAfterSigningOutStartsTheWorkspaceAgain() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules, setup: setup)
        await coordinator.signOut(eraseData: false)
        await setup.setStatus(.existingPINRequired(workspaceID: Self.workspaceID))

        await coordinator.signIn()
        await coordinator.submitUnlockPIN("004286")

        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(await setup.openCount == 2)
        #expect(modules.startedWorkspaces == [Self.workspaceID, Self.workspaceID])
    }

    /// Home holds notification routes from leaving until the return is decided, so a tap that wakes the app can't be
    /// taken before a lock replaces Home.
    @Test func theReturnIsUndecidedFromLeavingUntilTheAppIsBack() async {
        let clock = TestClock()
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: clock, modules: ModuleStartSpy(setup: nil))
        #expect(!coordinator.awaitingReturnDecision)

        coordinator.didEnterBackground()
        #expect(coordinator.awaitingReturnDecision)
        coordinator.willEnterForeground()

        #expect(!coordinator.awaitingReturnDecision)
        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
    }

    /// From the ISA-30 review: a background time left over after a lock locked the app again during normal use.
    @Test func aReturnWithoutGoingAwayAgainNeverLocks() async {
        let clock = TestClock()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules)
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        await coordinator.submitUnlockPIN("004286")

        clock.advance(10_000)
        coordinator.willEnterForeground()

        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
    }

    /// From the ISA-30 review: leaving while the PIN was being checked let Home open in the background, and the return
    /// skipped the lock.
    @Test(.timeLimit(.minutes(1))) func leavingWhileThePINIsCheckedStillLocksOnReturn() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        await setup.setSuspendUnlock(true)
        let modules = ModuleStartSpy(setup: nil)
        await setup.setRemembered(Self.remembered)
        await setup.setStoredAutoLock(.immediate)
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: modules, now: { clock.now })
        await coordinator.restore()
        // The account's own choice is read only once its workspace opens, so the default (Immediate) applies here.
        let unlocking = Task { await coordinator.submitUnlockPIN("004286") }
        await setup.waitForUnlockStart()
        #expect(coordinator.state == .unlocking(workspaceID: Self.workspaceID))

        coordinator.didEnterBackground()
        clock.advance(3_600)
        coordinator.willEnterForeground()
        await setup.releaseUnlock()
        await unlocking.value

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil), "The cancelled unlock never reaches Home")
        #expect(modules.startedWorkspaces.isEmpty)

        // ISA-32: nothing was started, so the next unlock opens and starts the workspace. Releasing resumes only the held
        // check, so the stub must stop holding or this unlock waits forever (the hang found in the first ISA-32 run).
        await setup.setSuspendUnlock(false)
        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(modules.startedWorkspaces == [Self.workspaceID])
    }

    /// ISA-32 (found by the lock UI test): a sign-out alert stayed above the PIN gate after a lock, still tappable. The
    /// lock now closes every presentation as the gate appears, and only then.
    @Test(.timeLimit(.minutes(1))) func aLockClosesEverythingPresentedAboveTheWorkspace() async {
        let clock = TestClock()
        let presentations = PresentationSpy()
        let coordinator = await unlockedCoordinator(autoLock: .fiveMinutes, clock: clock, modules: ModuleStartSpy(setup: nil), presentations: presentations)

        coordinator.didEnterBackground()
        clock.advance(60)
        coordinator.willEnterForeground()
        #expect(presentations.dismissals == 0, "No lock, nothing closed")

        coordinator.didEnterBackground()
        clock.advance(300)
        coordinator.willEnterForeground()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(presentations.dismissals == 1)
    }

    /// ISA-32: an erase confirmed in an alert that outlived a lock must not run; the gate itself offers only keep-data
    /// sign-out, which still works.
    @Test(.timeLimit(.minutes(1))) func anEraseSignOutFromTheLockedGateIsIgnored() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules, setup: setup)
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()

        await coordinator.signOut(eraseData: true)

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(await setup.erased.isEmpty)
        #expect(modules.stops == 0)
        #expect(modules.signedOut.isEmpty)
    }

    /// ISA-32 review: a failed unlock left the workspace (to the recovery screen) with its modules still running, and a
    /// sign-in as another account then started on top of them. Leaving the workspace by any route stops them first.
    @Test(.timeLimit(.minutes(1))) func aFailedUnlockThenAnotherAccountsSignInStopsTheOldModulesFirst() async throws {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let bootstrap = StubBootstrap()
        let auth = StubAuth()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules, setup: setup, bootstrap: bootstrap, auth: auth)
        modules.holdStops = true
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        await setup.setFailUnlock(true)

        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state == .localSetupError)
        #expect(coordinator.runningWorkspace == nil)

        let other = "01ARZ3NDEKTSV4RRFFQ69G5FAW"
        bootstrap.accountID = "user_other"
        await setup.setStatus(.needsPIN(workspaceID: other))
        let signingIn = Task { await coordinator.signIn() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(auth.signInCount == 0, "WorkOS sign-in waits for the old modules to stop")
        modules.releaseStops()
        await signingIn.value
        #expect(auth.signInCount == 1)
        await coordinator.submitPIN("135790")
        await coordinator.submitPIN("135790")

        #expect(coordinator.state == .home(workspaceID: other))
        #expect(modules.events == ["start \(Self.workspaceID)", "stop", "alerts \(Self.workspaceID)", "start \(other)"])
    }

    /// ISA-32 review: Try again from the recovery screen can land signed out; nothing of the old workspace runs there.
    @Test(.timeLimit(.minutes(1))) func tryAgainLandingSignedOutLeavesNothingRunning() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let sessions = StubSessions()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules, setup: setup, sessions: sessions)
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        await setup.setFailUnlock(true)
        await coordinator.submitUnlockPIN("004286")
        sessions.saved = nil

        await coordinator.restore()
        await coordinator.waitUntilLeft()

        #expect(coordinator.state == .signedOut)
        #expect(coordinator.runningWorkspace == nil)
        #expect(modules.stops == 1)
        #expect(modules.signedOut.map(\.workspaceID) == [Self.workspaceID])
    }

    /// ISA-32 review: the picker's erase must never remove a workspace whose modules are still stopping.
    @Test(.timeLimit(.minutes(1))) func thePickersEraseWaitsUntilTheLeftWorkspaceHasStopped() async throws {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let sessions = StubSessions()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: modules, setup: setup, sessions: sessions)
        modules.holdStops = true
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        await setup.setFailUnlock(true)
        await coordinator.submitUnlockPIN("004286")
        sessions.saved = nil
        await coordinator.restore()
        #expect(coordinator.state == .signedOut)

        let erasing = Task { try await coordinator.eraseRememberedAccount(RememberedAccountSummary(accountID: "user_server", workspaceID: Self.workspaceID, createdAtMilliseconds: 1)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await setup.erased.isEmpty, "Still stopping")

        modules.releaseStops()
        try await erasing.value
        #expect(await setup.erased == [Self.workspaceID])
    }

    /// ISA-32 review: a lock during the open cancels the start, not the open; the next unlock joins that open instead
    /// of opening the same database again at the same time.
    @Test(.timeLimit(.minutes(1))) func anUnlockAfterALockDuringTheOpenJoinsTheOpenInFlight() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        await setup.setSuspendOpen(true)
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await rememberedCoordinator(setup: setup, modules: modules, clock: clock)
        await coordinator.restore()
        let first = Task { await coordinator.submitUnlockPIN("004286") }
        await setup.waitForOpenStart()
        coordinator.didEnterBackground()
        clock.advance(3_600)
        coordinator.willEnterForeground()

        let second = Task { await coordinator.submitUnlockPIN("004286") }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.state == .startingWorkspace(workspaceID: Self.workspaceID))
        await setup.releaseOpen()
        await first.value
        await second.value

        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(await setup.openCalls == 1)
        #expect(modules.startedWorkspaces == [Self.workspaceID])
    }

    /// Signing out from the gate while a start is still in flight: the start never brings Home back, and nothing is left
    /// marked running.
    @Test(.timeLimit(.minutes(1))) func signingOutWhileAHeldStartIsInFlight() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        modules.holdStarts = true
        let coordinator = await rememberedCoordinator(setup: setup, modules: modules, clock: clock)
        await coordinator.restore()
        let unlocking = Task { await coordinator.submitUnlockPIN("004286") }
        await modules.waitForStart()
        coordinator.didEnterBackground()
        clock.advance(3_600)
        coordinator.willEnterForeground()

        await coordinator.signOut(eraseData: false)
        modules.releaseStarts()
        await unlocking.value

        #expect(coordinator.state == .signedOut)
        #expect(coordinator.runningWorkspace == nil)
        #expect(modules.events == ["start \(Self.workspaceID)", "stop", "alerts \(Self.workspaceID)"])
    }

    /// ISA-32: the shell's open screens are kept across a lock (same run) but start fresh for a new run, so signing out
    /// and in again, or another account, never lands on the screen someone left. Since ISA-86 that is the whole stack, so
    /// Settings > Permissions survives a lock too.
    @Test func theShellsNavigationIsKeptForOneRunOfAWorkspaceOnly() {
        let store = ShellNavigationStore()
        let first = RootCoordinator.RunningWorkspace(accountID: "user_server", workspaceID: Self.workspaceID, start: 1)
        let navigation = store.navigation(for: first)
        navigation.push(.settings)
        navigation.push(.permissions)
        navigation.isBarCollapsed = true

        #expect(store.navigation(for: first) === navigation, "The same after a lock")
        #expect(store.navigation(for: first).stack == [.settings, .permissions])
        #expect(store.navigation(for: first).isBarCollapsed, "A shrunk bar stays shrunk across a lock")
        let again = store.navigation(for: RootCoordinator.RunningWorkspace(accountID: "user_server", workspaceID: Self.workspaceID, start: 2))
        #expect(again !== navigation)
        #expect(again.stack.isEmpty)
        #expect(!again.isBarCollapsed, "A new run starts with the full bar")
    }

    /// ISA-32 review: a route or Recents open finishing after a lock must not move navigation behind the gate.
    @Test func aLateRouteMovesNavigationOnlyWhileHomeShows() {
        let navigation = ShellNavigation()
        navigation.showRecents()
        navigation.push(.settings)

        #expect(!navigation.showOpenedModule(isHome: false))
        #expect(!navigation.showNotifications(isHome: false))
        #expect(navigation.stack == [.recents, .settings])

        #expect(navigation.showNotifications(isHome: true))
        #expect(navigation.stack == [.notifications])
        #expect(navigation.showOpenedModule(isHome: true))
        #expect(navigation.stack.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aLockKeepsTheRunningWorkspaceAndSigningOutEndsIt() async {
        let clock = TestClock()
        let coordinator = await unlockedCoordinator(autoLock: .immediate, clock: clock, modules: ModuleStartSpy(setup: nil))
        let run = coordinator.runningWorkspace
        #expect(run?.workspaceID == Self.workspaceID)
        #expect(run?.accountID == "user_server", "Skipping the start needs the same account too")

        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.runningWorkspace == run)

        await coordinator.signOut(eraseData: false)
        #expect(coordinator.runningWorkspace == nil)
    }

    /// ISA-32: the V1 spec's default is Immediate, for an account that never chose; a stored choice is kept.
    @Test(.timeLimit(.minutes(1))) func theDefaultIsImmediateWhenNoChoiceWasMade() async {
        let clock = TestClock()
        let coordinator = await unlockedCoordinator(autoLock: nil, clock: clock, modules: ModuleStartSpy(setup: nil))
        #expect(AutoLock.defaultValue == .immediate)
        #expect(coordinator.autoLock == .immediate)

        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil), "Any time away locks")
    }

    @Test(.timeLimit(.minutes(1))) func aStoredChoiceIsKeptOverTheDefault() async {
        let coordinator = await unlockedCoordinator(autoLock: .fiveMinutes, clock: TestClock(), modules: ModuleStartSpy(setup: nil))
        #expect(coordinator.autoLock == .fiveMinutes)
    }

    @Test func aChoiceIsSavedForTheOpenAccountAndUsedFromThenOn() async throws {
        let clock = TestClock()
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = await unlockedCoordinator(autoLock: .never, clock: clock, modules: modules, setup: setup)

        try await coordinator.setAutoLock(.immediate)
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()

        #expect(await setup.storedAutoLock == .immediate)
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
    }

    /// Time away from the PIN gate itself changes nothing: it is already locked, and nothing is stopped.
    @Test func goingAwayFromThePINGateChangesNothing() async {
        let clock = TestClock()
        let setup = StubLocalSetup()
        await setup.setRemembered(Self.remembered)
        await setup.setStoredAutoLock(.immediate)
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        sessions.accountID = "user_server"
        let modules = ModuleStartSpy(setup: nil)
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup, modules: modules, now: { clock.now })
        await coordinator.restore()

        coordinator.didEnterBackground()
        clock.advance(10_000)
        coordinator.willEnterForeground()

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(modules.stops == 0)
    }

    @Test func coldLaunchWithRememberedAccountShowsPINGateWithoutTheNetwork() async {
        let setup = StubLocalSetup()
        let bootstrap = StubBootstrap()
        bootstrap.failNext = true
        let modules = ModuleStartSpy(setup: setup)
        let coordinator = await rememberedCoordinator(setup: setup, bootstrap: bootstrap, modules: modules)

        await coordinator.restore()

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(bootstrap.requestCount == 0)
        #expect(await setup.openCount == 0)
        #expect(modules.startedWorkspaces.isEmpty)
    }

    @Test func correctPINOpensTheWorkspaceThenStartsModulesThenShowsHome() async {
        let setup = StubLocalSetup()
        let modules = ModuleStartSpy(setup: setup)
        let coordinator = await rememberedCoordinator(setup: setup, modules: modules)
        await coordinator.restore()

        await coordinator.submitUnlockPIN("004286")

        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(await setup.unlockRequests == [UnlockRequest(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")])
        #expect(await setup.openCount == 1)
        #expect(modules.startedWorkspaces == [Self.workspaceID])
        #expect(modules.startedAccounts == ["user_server"])
        #expect(modules.openCountAtStart == [1])
    }

    @Test func wrongPINStaysLockedAndNeverOpensTheWorkspace() async {
        let setup = StubLocalSetup()
        await setup.queueUnlockResults([.wrongPIN, .lockedOut(retryAfterMilliseconds: 29_001)])
        let modules = ModuleStartSpy(setup: setup)
        let coordinator = await rememberedCoordinator(setup: setup, modules: modules)
        await coordinator.restore()

        await coordinator.submitUnlockPIN("999999")
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .wrongPIN))
        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 30)))
        #expect(await setup.openCount == 0)
        #expect(modules.startedWorkspaces.isEmpty)
    }

    @Test func malformedUnlockPINIsRejectedWithoutCountingAnAttempt() async {
        let setup = StubLocalSetup()
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()

        for pin in ["12345", "1234567", "12345a", "１２３４５６"] {
            await coordinator.submitUnlockPIN(pin)
            #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .invalidFormat))
        }
        #expect(await setup.unlockRequests.isEmpty)
    }

    @Test func rememberedAccountWithoutASavedSessionMustSignInFirst() async {
        let setup = StubLocalSetup()
        await setup.setRemembered(Self.remembered)
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup)

        await coordinator.restore()

        #expect(coordinator.state == .signedOut)
    }

    @Test func workspaceStartFailureNeverShowsHomeAndRetryReturnsToThePINGate() async {
        let setup = StubLocalSetup()
        await setup.setFailOpen(true)
        let modules = ModuleStartSpy(setup: setup)
        let coordinator = await rememberedCoordinator(setup: setup, modules: modules)
        await coordinator.restore()

        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state == .localSetupError)
        #expect(modules.startedWorkspaces.isEmpty)

        await coordinator.restore()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
    }

    @Test func aWorkspaceFailureIsRecordedWithItsCodeAndWhetherABackupCanBeRestored() async {
        let setup = StubLocalSetup()
        await setup.setFailOpen(true)
        await setup.setOpenError(.shellMigrationFailed)
        await setup.setBackupExists(true)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()

        await coordinator.submitUnlockPIN("004286")

        #expect(coordinator.state == .localSetupError)
        #expect(coordinator.setupFailure == .init(error: .shellMigrationFailed, workspaceID: Self.workspaceID, canRestore: true))
        #expect(coordinator.setupFailure?.code == "shell_migration_failed")
    }

    @Test func restoringTheBackupGoesBackToThePINGateNeverStraightHome() async {
        let setup = StubLocalSetup()
        await setup.setFailOpen(true)
        await setup.setOpenError(.shellMigrationFailed)
        await setup.setBackupExists(true)
        let modules = ModuleStartSpy(setup: setup)
        let coordinator = await rememberedCoordinator(setup: setup, modules: modules)
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")

        await coordinator.restoreShellBackup()

        #expect(await setup.restoredWorkspaces == [Self.workspaceID])
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(coordinator.setupFailure == nil)
        #expect(modules.startedWorkspaces.isEmpty, "Nothing opens until the PIN")
    }

    /// Restoring would discard what a newer build wrote, so that failure only offers updating the app.
    @Test func aWorkspaceFromANewerBuildIsNeverOfferedARestore() async {
        let setup = StubLocalSetup()
        await setup.setFailOpen(true)
        await setup.setOpenError(.shellNewerThanApp)
        await setup.setBackupExists(true)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")

        #expect(coordinator.setupFailure?.canRestore == false)
        await coordinator.restoreShellBackup()
        #expect(await setup.restoredWorkspaces.isEmpty)
    }

    /// From the ISA-29 data-safety review: a full disk, a transient error, or an account mismatch left a live database that
    /// is fine; offering restore there would silently discard everything since the backup.
    @Test(arguments: [LocalSetupError.shellBackupFailed, .damagedWorkspace, .missingCredential])
    func restoreIsOfferedOnlyWhereTheBackupIsTheFix(_ error: LocalSetupError) async {
        let setup = StubLocalSetup()
        await setup.setFailOpen(true)
        await setup.setOpenError(error)
        await setup.setBackupExists(true)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")

        #expect(coordinator.setupFailure?.canRestore == false)
    }

    @Test func aCorruptDatabaseOffersTheBackup() async {
        let setup = StubLocalSetup()
        await setup.setFailOpen(true)
        await setup.setOpenError(.shellDatabaseCorrupt)
        await setup.setBackupExists(true)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")

        #expect(coordinator.setupFailure?.canRestore == true)
    }

    @Test func withoutABackupNoRestoreIsOffered() async {
        let setup = StubLocalSetup()
        await setup.setFailOpen(true)
        await setup.setOpenError(.damagedWorkspace)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")

        #expect(coordinator.setupFailure?.canRestore == false)
    }

    @Test func aFailedRestoreStaysOnTheRecoveryScreenAndSaysWhy() async {
        let setup = StubLocalSetup()
        await setup.setFailOpen(true)
        await setup.setOpenError(.shellMigrationFailed)
        await setup.setBackupExists(true)
        await setup.setRestoreError(.damagedWorkspace)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()
        await coordinator.submitUnlockPIN("004286")

        await coordinator.restoreShellBackup()

        #expect(coordinator.state == .localSetupError)
        #expect(coordinator.setupFailure?.restoreFailedCode == "damaged_workspace")
    }

    @Test func everySetupErrorHasAStableCodeAndAPlainExplanation() {
        let all: [LocalSetupError] = [.invalidIdentity, .invalidWorkspaceID, .damagedWorkspace, .missingCredential, .invalidCredential, .credentialAlreadyExists, .invalidPIN, .shellBackupFailed, .shellMigrationFailed, .shellNewerThanApp, .noShellBackup, .shellDatabaseCorrupt]
        #expect(all.filter(\.restoreHelps) == [.shellMigrationFailed, .shellDatabaseCorrupt])
        #expect(Set(all.map(\.code)).count == all.count)
        #expect(all.allSatisfy { $0.code.allSatisfy { $0.isLowercase || $0 == "_" } })
        #expect(SetupRecoveryView.explanation(for: .shellNewerThanApp).contains("Update the app"))
        #expect(SetupRecoveryView.explanation(for: nil) == "Something went wrong while opening your workspace.")
    }

    @Test func unlockStorageFailureStaysOffHome() async {
        let setup = StubLocalSetup()
        await setup.setFailUnlock(true)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()

        await coordinator.submitUnlockPIN("004286")

        #expect(coordinator.state == .localSetupError)
        #expect(await setup.openCount == 0)
    }

    @Test func staleUnlockCompletionCannotOpenANewerFlow() async {
        let setup = StubLocalSetup()
        await setup.setSuspendUnlock(true)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()

        let first = Task { await coordinator.submitUnlockPIN("004286") }
        await setup.waitForUnlockStart()
        #expect(coordinator.state == .unlocking(workspaceID: Self.workspaceID))
        await coordinator.submitUnlockPIN("004286")
        #expect(await setup.unlockRequests.count == 1)

        await coordinator.restore()
        await setup.releaseUnlock()
        await first.value
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(await setup.openCount == 0)
    }

    @Test func sessionConfirmedForAnotherAccountDoesNotOpenTheRememberedPINGate() async {
        for binding in ["someone_else", nil] as [String?] {
            let setup = StubLocalSetup()
            await setup.setRemembered(Self.remembered)
            let sessions = StubSessions()
            sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
            sessions.accountID = binding
            let bootstrap = StubBootstrap()
            let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap, setup: setup)

            await coordinator.restore()

            #expect(bootstrap.requestCount == 1, "binding \(binding ?? "nil")")
            #expect(coordinator.state == .pinCreation(workspaceID: Self.workspaceID, phase: .create, message: nil))
            #expect(sessions.accountID == "user_server")
        }
    }

    @Test func newSignInDropsTheOldBindingUntilTheServerConfirmsTheAccount() async {
        let sessions = StubSessions()
        sessions.accountID = "previous_user"
        let bootstrap = StubBootstrap()
        bootstrap.failNext = true
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap, setup: StubLocalSetup())

        await coordinator.signIn()
        #expect(coordinator.state == .recoverableError)
        #expect(sessions.accountID == nil)

        await coordinator.retryBootstrap()
        #expect(sessions.accountID == "user_server")
    }

    @Test func oldBindingIsClearedBeforeTheNewSessionIsWritten() async {
        let sessions = StubSessions()
        sessions.saved = AuthTokens(accessToken: "previous-access", refreshToken: "previous-refresh")
        sessions.accountID = "previous_user"
        sessions.failNextSave = true
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: StubLocalSetup())

        await coordinator.signIn()

        #expect(sessions.accountID == nil)
    }

    @Test func offlineUnlockWorksForAnAccountThatIsNotTheMostRecentlyUsed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa16-root-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = UnlockTestClock(1_800_000_000_000)
        let credentials = UnlockTestCredentials()
        let sessions = StubSessions()
        let bootstrap = StubBootstrap()
        func launch() -> RootCoordinator {
            let setup = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), nowMilliseconds: clock.read, bootClock: clock.boot)
            return RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap, setup: setup)
        }
        func createAccount(_ accountID: String, pin: String) async -> String? {
            bootstrap.accountID = accountID
            let coordinator = launch()
            await coordinator.signIn()
            await coordinator.submitPIN(pin)
            await coordinator.submitPIN(pin)
            clock.advance(1_000)
            guard case let .home(workspaceID) = coordinator.state else { return nil }
            return workspaceID
        }
        let olderWorkspace = await createAccount("user_older", pin: "111111")
        _ = await createAccount("user_newer", pin: "222222")

        bootstrap.accountID = "user_older"
        let reLogin = launch()
        await reLogin.signIn()
        #expect(reLogin.state == .locked(workspaceID: olderWorkspace ?? "", feedback: nil))

        bootstrap.failNext = true
        let offline = launch()
        await offline.restore()
        #expect(offline.state == .locked(workspaceID: olderWorkspace ?? "", feedback: nil))
        await offline.submitUnlockPIN("111111")
        #expect(offline.state == .home(workspaceID: olderWorkspace ?? ""))
    }

    @Test func pinThatAlreadyExistsGoesBackThroughSetupInsteadOfAStaleGate() async {
        let setup = StubLocalSetup()
        let bootstrap = StubBootstrap()
        let coordinator = RootCoordinator(auth: StubAuth(), sessions: StubSessions(), installations: StubInstallations(), bootstrap: bootstrap, setup: setup)
        await coordinator.signIn()
        await coordinator.submitPIN("004286")
        await setup.setCreateError(LocalSetupError.credentialAlreadyExists)
        await setup.setStatus(.existingPINRequired(workspaceID: Self.workspaceID))
        bootstrap.failNext = true

        await coordinator.submitPIN("004286")

        #expect(bootstrap.requestCount == 1)
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(await setup.openCount == 0)
    }

    @Test func lockoutMessagesUseCorrectUnitsAndGrammar() {
        let cases: [(Int, String)] = [
            (1, "Too many attempts. Try again in 1 second."),
            (30, "Too many attempts. Try again in 30 seconds."),
            (59, "Too many attempts. Try again in 59 seconds."),
            (60, "Too many attempts. Try again in 1 minute."),
            (61, "Too many attempts. Try again in 2 minutes."),
            (300, "Too many attempts. Try again in 5 minutes."),
            (1_800, "Too many attempts. Try again in 30 minutes.")
        ]
        for (seconds, message) in cases {
            #expect(RootCoordinator.UnlockFeedback.lockedOut(retryAfterSeconds: seconds).message == message)
        }
        #expect(RootCoordinator.UnlockFeedback.wrongPIN.message == "Incorrect PIN. Try again.")
        #expect(RootCoordinator.UnlockFeedback.invalidFormat.message == "Enter exactly six digits.")
    }

    @Test func coldLaunchDuringALockoutShowsItBeforeAnyPINIsTyped() async {
        let setup = StubLocalSetup()
        await setup.setLockoutRemaining(1_200_001)
        let coordinator = await rememberedCoordinator(setup: setup)

        await coordinator.restore()

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 1_201)))
        #expect(await setup.unlockRequests.isEmpty)
    }

    @Test func expiredLockoutClearsTheMessageOnlyWhenTheServiceAgrees() async {
        let setup = StubLocalSetup()
        await setup.setLockoutRemaining(5_000)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()

        await coordinator.refreshLockout()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 5)))

        await setup.setLockoutRemaining(nil)
        await coordinator.refreshLockout()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
    }

    @Test func lockedOutGateIgnoresSubmissionsUntilTheLockoutIsCleared() async {
        let setup = StubLocalSetup()
        await setup.setLockoutRemaining(5_000)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()

        await coordinator.submitUnlockPIN("004286")

        #expect(await setup.unlockRequests.isEmpty)
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 5)))
    }

    @Test func failedLockoutReadStillShowsTheGateBecauseUnlockRechecks() async {
        let setup = StubLocalSetup()
        await setup.setLockoutReadFails(true)
        let coordinator = await rememberedCoordinator(setup: setup)

        await coordinator.restore()

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
    }

    @Test func waitingOutALockoutKeepsCheckingUntilTheGateReopens() async {
        let setup = StubLocalSetup()
        await setup.setLockoutRemaining(5_000)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()
        var sleeps: [Int] = []

        // The second check reports the same time left, which must not stop the wait.
        await coordinator.waitOutLockout { seconds in
            sleeps.append(seconds)
            if sleeps.count == 2 { await setup.setLockoutRemaining(nil) }
        }

        #expect(sleeps == [5, 5])
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
    }

    @Test func waitingOutALongLockoutRechecksAtLeastEveryMinuteSoTheMessageCountsDown() async {
        let setup = StubLocalSetup()
        await setup.setLockoutRemaining(150_000)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()
        var sleeps: [Int] = []

        await coordinator.waitOutLockout { seconds in
            sleeps.append(seconds)
            let left: [Int64?] = [90_000, 30_000, nil]
            await setup.setLockoutRemaining(left[sleeps.count - 1])
        }

        #expect(sleeps == [60, 60, 30])
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
    }

    @Test func waitingOutALockoutStopsWhenTheSleepIsCancelled() async {
        let setup = StubLocalSetup()
        await setup.setLockoutRemaining(5_000)
        let coordinator = await rememberedCoordinator(setup: setup)
        await coordinator.restore()

        await coordinator.waitOutLockout { _ in throw CancellationError() }

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 5)))
    }

    @Test func lockoutScreenReopensAfterARebootWithABackwardClock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa16-root-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = UnlockTestClock(1_800_000_000_000)
        let credentials = UnlockTestCredentials()
        let sessions = StubSessions()
        func launch() -> RootCoordinator {
            let setup = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { Self.workspaceID }, nowMilliseconds: clock.read, bootClock: clock.boot)
            return RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: StubBootstrap(), setup: setup)
        }
        let first = launch()
        await first.signIn()
        await first.submitPIN("004286")
        await first.submitPIN("004286")
        let locking = launch()
        await locking.restore()
        for _ in 1...5 { await locking.submitUnlockPIN("999999") }

        clock.reboot()
        clock.changeWallClock(by: -3_600_000)
        let afterReboot = launch()
        await afterReboot.restore()
        #expect(afterReboot.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 30)))
        var sleeps = 0
        await afterReboot.waitOutLockout { seconds in
            sleeps += 1
            // Guard against the old endless loop so the test fails instead of hanging.
            if sleeps > 3 { throw CancellationError() }
            clock.advance(Int64(seconds) * 1_000)
        }

        #expect(sleeps == 1)
        #expect(afterReboot.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
    }

    /// Root journey across simulated process restarts with the real setup service and a temporary workspace.
    @Test func persistedJourneyFromFirstPINThroughRestartsAndLockout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa16-root-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = UnlockTestClock(1_800_000_000_000)
        let credentials = UnlockTestCredentials()
        let sessions = StubSessions()
        func launch(_ bootstrap: StubBootstrap? = nil) -> (RootCoordinator, ModuleStartSpy) {
            let setup = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { Self.workspaceID }, nowMilliseconds: clock.read, bootClock: clock.boot)
            let modules = ModuleStartSpy(setup: nil)
            return (RootCoordinator(auth: StubAuth(), sessions: sessions, installations: StubInstallations(), bootstrap: bootstrap ?? StubBootstrap(), setup: setup, modules: modules), modules)
        }

        let (first, firstModules) = launch()
        await first.signIn()
        await first.submitPIN("004286")
        await first.submitPIN("004286")
        #expect(first.state == .home(workspaceID: Self.workspaceID))
        #expect(firstModules.startedWorkspaces == [Self.workspaceID])

        let offline = StubBootstrap()
        offline.failNext = true
        let (second, secondModules) = launch(offline)
        await second.restore()
        #expect(second.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        for _ in 1...4 { await second.submitUnlockPIN("999999") }
        #expect(second.state == .locked(workspaceID: Self.workspaceID, feedback: .wrongPIN))
        await second.submitUnlockPIN("999999")
        #expect(second.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 30)))
        #expect(secondModules.startedWorkspaces.isEmpty)
        #expect(offline.requestCount == 0)

        clock.advance(10_000)
        let (third, thirdModules) = launch()
        await third.restore()
        #expect(third.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 20)))
        await third.submitUnlockPIN("004286")
        #expect(third.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 20)))

        clock.advance(20_000)
        await third.refreshLockout()
        #expect(third.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        await third.submitUnlockPIN("004286")
        #expect(third.state == .home(workspaceID: Self.workspaceID))
        #expect(thirdModules.startedWorkspaces == [Self.workspaceID])
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite").path))
    }
}

struct UnlockRequest: Equatable {
    let accountID: String
    let workspaceID: String
    let pin: String
}

@MainActor private final class ModuleStartSpy: ModuleStartHook {
    private let setup: StubLocalSetup?
    var startedWorkspaces: [String] = []
    var startedAccounts: [String] = []
    var openCountAtStart: [Int] = []

    init(setup: StubLocalSetup?) { self.setup = setup }

    /// When set, a start waits until `releaseStarts()`.
    var holdStarts = false
    private var heldStart: CheckedContinuation<Void, Never>?
    private var startWaiter: CheckedContinuation<Void, Never>?
    func waitForStart() async {
        if heldStart != nil { return }
        await withCheckedContinuation { startWaiter = $0 }
    }
    func releaseStarts() {
        holdStarts = false
        heldStart?.resume()
        heldStart = nil
    }

    /// Starts, stops, and alert removals in the order they happened.
    var events: [String] = []

    func startModules(accountID: String, workspaceID: String) async {
        events.append("start \(workspaceID)")
        startedWorkspaces.append(workspaceID)
        startedAccounts.append(accountID)
        if let setup { openCountAtStart.append(await setup.openCount) }
        if holdStarts {
            await withCheckedContinuation { continuation in
                heldStart = continuation
                startWaiter?.resume()
                startWaiter = nil
            }
        }
    }

    var stops = 0
    /// When set, a stop waits until `releaseStops()`.
    var holdStops = false
    private var heldStop: CheckedContinuation<Void, Never>?
    func releaseStops() {
        holdStops = false
        heldStop?.resume()
        heldStop = nil
    }

    var signedOut: [(workspaceID: String, erased: Bool)] = []
    func accountSignedOut(workspaceID: String, erased: Bool) async {
        events.append("alerts \(workspaceID)")
        signedOut.append((workspaceID, erased))
    }

    var cleanups: [(accountID: String, workspaceID: String)] = []
    /// Runs inside the cleanup, so a test can see what was true at that moment.
    var onCleanup: (() async -> Void)?
    func cleanUpExternalData(accountID: String, workspaceID: String) async {
        cleanups.append((accountID, workspaceID))
        await onCleanup?()
    }

    func stopModules() async {
        events.append("stop")
        stops += 1
        if holdStops { await withCheckedContinuation { heldStop = $0 } }
    }
}

@MainActor private final class PresentationSpy: PresentationDismissing {
    var dismissals = 0
    func dismissAll() { dismissals += 1 }
}

/// A clock the test moves by hand.
@MainActor private final class TestClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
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

    func replace(_ credential: PINCredential) throws { values[credential.workspaceID] = credential }

    func remove(workspaceID: String) throws { values[workspaceID] = nil }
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
    var preparedEmails: [String?] = []
    func prepare(accountID: String, email: String?) async throws -> LocalSetupStatus {
        preparedEmails.append(email)
        return status
    }

    private var createError: Error?
    func setCreateError(_ error: Error?) { createError = error }

    private var lockoutRemainingMilliseconds: Int64?
    private var lockoutReadFails = false
    func setLockoutRemaining(_ value: Int64?) { lockoutRemainingMilliseconds = value }
    func setLockoutReadFails(_ value: Bool) { lockoutReadFails = value }
    func lockoutRemaining(accountID: String, workspaceID: String) async throws -> Int64? {
        if lockoutReadFails { throw LocalSetupError.damagedWorkspace }
        return lockoutRemainingMilliseconds
    }

    var remembered: RememberedAccount?
    var unlockRequests: [UnlockRequest] = []
    var openCount = 0
    private var unlockResults: [PINUnlockResult] = []
    private var failOpen = false
    private var failUnlock = false
    private var suspendUnlock = false
    private var unlockGate: CheckedContinuation<Void, Never>?
    private var unlockStartedWaiter: CheckedContinuation<Void, Never>?

    func setRemembered(_ account: RememberedAccount?) { remembered = account }
    func queueUnlockResults(_ results: [PINUnlockResult]) { unlockResults = results }
    func setFailOpen(_ value: Bool) { failOpen = value }
    private var openError: LocalSetupError = .damagedWorkspace
    func setOpenError(_ error: LocalSetupError) { openError = error }
    private var backupExists = false
    func setBackupExists(_ value: Bool) { backupExists = value }
    private var restoreError: LocalSetupError?
    func setRestoreError(_ error: LocalSetupError?) { restoreError = error }
    var restoredWorkspaces: [String] = []
    func hasShellBackup(accountID: String, workspaceID: String) async -> Bool { backupExists }
    var accounts: [RememberedAccountSummary] = []
    func setAccounts(_ value: [RememberedAccountSummary]) { accounts = value }
    var erased: [String] = []
    private var eraseError: LocalSetupError? = nil
    func setEraseError(_ error: LocalSetupError?) { eraseError = error }
    func rememberedAccounts() async throws -> [RememberedAccountSummary] {
        rememberedAccountsReads += 1
        return accounts
    }
    var rememberedAccountsReads = 0
    func savedEmail(accountID: String) async -> String? { accounts.first { $0.accountID == accountID }?.email }
    func saveEmail(accountID: String, email: String?) async throws {}
    func eraseAccount(accountID: String, workspaceID: String) async throws {
        if let eraseError { throw eraseError }
        erased.append(workspaceID)
        accounts.removeAll { $0.workspaceID == workspaceID }
        if remembered?.workspaceID == workspaceID { remembered = nil }
    }
    var storedAutoLock: AutoLock? = nil
    func setStoredAutoLock(_ value: AutoLock?) { storedAutoLock = value }
    func autoLock(accountID: String, workspaceID: String) async throws -> AutoLock { storedAutoLock ?? .defaultValue }
    func setAutoLock(_ value: AutoLock, accountID: String, workspaceID: String) async throws { storedAutoLock = value }
    func restoreShellBackup(accountID: String, workspaceID: String) async throws {
        if let restoreError { throw restoreError }
        restoredWorkspaces.append(workspaceID)
        // A restored database opens normally.
        failOpen = false
    }
    func setFailUnlock(_ value: Bool) { failUnlock = value }
    func setSuspendUnlock(_ value: Bool) { suspendUnlock = value }
    func waitForUnlockStart() async {
        if unlockGate != nil { return }
        await withCheckedContinuation { unlockStartedWaiter = $0 }
    }
    func releaseUnlock() {
        unlockGate?.resume()
        unlockGate = nil
    }

    func rememberedAccount(accountID: String) async throws -> RememberedAccount? {
        remembered?.accountID == accountID ? remembered : nil
    }

    func unlock(accountID: String, workspaceID: String, pin: String) async throws -> PINUnlockResult {
        unlockRequests.append(UnlockRequest(accountID: accountID, workspaceID: workspaceID, pin: pin))
        if suspendUnlock {
            await withCheckedContinuation { continuation in
                unlockGate = continuation
                unlockStartedWaiter?.resume()
                unlockStartedWaiter = nil
            }
        }
        if failUnlock { throw LocalSetupError.missingCredential }
        return unlockResults.isEmpty ? .unlocked : unlockResults.removeFirst()
    }

    private var suspendOpen = false
    private var openGate: CheckedContinuation<Void, Never>?
    private var openStartedWaiter: CheckedContinuation<Void, Never>?
    func setSuspendOpen(_ value: Bool) { suspendOpen = value }
    func waitForOpenStart() async {
        if openGate != nil { return }
        await withCheckedContinuation { openStartedWaiter = $0 }
    }
    /// Lets the held open finish; later opens no longer wait.
    func releaseOpen() {
        suspendOpen = false
        openGate?.resume()
        openGate = nil
    }

    /// Every call, counted on entry (`openCount` counts only the ones that finished).
    var openCalls = 0

    func openWorkspace(accountID: String, workspaceID: String) async throws {
        openCalls += 1
        if suspendOpen {
            await withCheckedContinuation { continuation in
                openGate = continuation
                openStartedWaiter?.resume()
                openStartedWaiter = nil
            }
        }
        if failOpen { throw openError }
        openCount += 1
    }
    var replacedPINs: [UnlockRequest] = []
    func replacePIN(accountID: String, workspaceID: String, pin: String) async throws {
        replacedPINs.append(UnlockRequest(accountID: accountID, workspaceID: workspaceID, pin: pin))
    }
    var lastCreatedPIN: String?
    func createPIN(accountID: String, workspaceID: String, pin: String) async throws {
        createCount += 1
        lastCreatedPIN = pin
        if let createError { throw createError }
        if suspendCreate {
            await withCheckedContinuation { continuation in
                createGate = continuation
                createStartedWaiter?.resume()
                createStartedWaiter = nil
            }
        }
    }
}

/// The construction these tests were written against: each coordinator gets its own AuthSession over the stubs.
private extension RootCoordinator {
    convenience init(auth: AuthProvider, sessions: SessionStore, installations: InstallationStore, bootstrap: BootstrapClient, setup: any LocalSetupServicing, modules: (any ModuleStartHook)? = nil, presentations: (any PresentationDismissing)? = nil, serverLogout: (any ServerLogoutClient)? = nil, serverLogoutTimer: ManualLogoutTimer? = nil, now: @escaping () -> Date = Date.init) {
        let authSession = if let serverLogoutTimer {
            AuthSession(auth: auth, sessions: sessions, installations: installations, bootstrap: bootstrap, serverLogout: serverLogout, serverLogoutSleep: serverLogoutTimer.sleep)
        } else {
            AuthSession(auth: auth, sessions: sessions, installations: installations, bootstrap: bootstrap, serverLogout: serverLogout)
        }
        self.init(authSession: authSession, setup: setup, modules: modules, presentations: presentations, now: now)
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
        if rejectRefresh || refreshCount == rejectRefreshOnCall { throw ServerAuthError.unauthorized }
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
    var accountID: String?
    var failNextSave = false

    func save(_ tokens: AuthTokens) async throws {
        if failNextSave {
            failNextSave = false
            throw URLError(.cannotWriteToFile)
        }
        saved = tokens
    }

    func load() async throws -> AuthTokens? { saved }

    /// Saving this account ID suspends until `releaseAccountSave()`.
    var suspendAccountSave: String?
    private var accountSaveGate: CheckedContinuation<Void, Never>?
    private var accountSaveWaiter: CheckedContinuation<Void, Never>?

    func saveAccountID(_ accountID: String?) async throws {
        if let accountID, accountID == suspendAccountSave {
            await withCheckedContinuation { gate in
                accountSaveGate = gate
                accountSaveWaiter?.resume()
                accountSaveWaiter = nil
            }
        }
        self.accountID = accountID
    }

    func waitForSuspendedAccountSave() async {
        if accountSaveGate != nil { return }
        await withCheckedContinuation { accountSaveWaiter = $0 }
    }

    func releaseAccountSave() {
        accountSaveGate?.resume()
        accountSaveGate = nil
    }

    func loadAccountID() async throws -> String? { accountID }

    var failClear = false
    func clear() async throws {
        if failClear { throw URLError(.cannotRemoveFile) }
        saved = nil
        accountID = nil
    }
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

    var accountID = "user_server"
    var email: String?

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
            throw ServerAuthError.unauthorized
        }
        return BootstrapIdentity(accountID: accountID, deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", email: email)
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
