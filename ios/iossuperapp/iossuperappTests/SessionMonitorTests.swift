import Foundation
import Testing
@testable import iossuperapp

/// ISA-42: the session check on its own: when it runs, and how it sorts what the server and WorkOS answered.
@MainActor
struct SessionMonitorTests {
    private let saved = AuthTokens(accessToken: "access", refreshToken: "refresh")

    private func makeMonitor(_ bootstrap: CheckBootstrap, auth: CheckAuth? = nil, sessions: CheckSessions? = nil, installations: CheckInstallation? = nil, clock: CheckClock? = nil) -> SessionMonitor {
        let sessions = sessions ?? CheckSessions(saved: saved)
        let clock = clock ?? CheckClock()
        let session = AuthSession(auth: auth ?? CheckAuth(), sessions: sessions, installations: installations ?? CheckInstallation(), bootstrap: bootstrap)
        return SessionMonitor(authSession: session, now: { clock.now })
    }

    private func check(_ monitor: SessionMonitor, accountID: String = "user_one") async -> SessionMonitor.Result? {
        await monitor.checkIfDue(accountID: accountID, isCurrent: { true })?.value
    }

    // MARK: When it runs

    @Test(.timeLimit(.minutes(1))) func aFineSessionIsConfirmedWithoutARefresh() async {
        let bootstrap = CheckBootstrap()
        let auth = CheckAuth()
        let monitor = makeMonitor(bootstrap, auth: auth)

        #expect(await check(monitor) == .confirmed(CheckBootstrap.identity("user_one")))
        // Refreshing only when the server asks for it (a 401), never ahead of time.
        #expect(auth.refreshCount == 0)
        #expect(bootstrap.tokens == ["access"])
    }

    @Test(.timeLimit(.minutes(1))) func atMostOneCheckPerFifteenMinutes() async {
        let bootstrap = CheckBootstrap()
        let clock = CheckClock()
        let monitor = makeMonitor(bootstrap, clock: clock)

        #expect(await check(monitor) != nil)
        clock.advance(15 * 60 - 1)
        #expect(monitor.checkIfDue(accountID: "user_one", isCurrent: { true }) == nil)
        clock.advance(1)
        #expect(await check(monitor) != nil)
        #expect(bootstrap.tokens.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func aConfirmationRecordedElsewhereCountsTowardTheInterval() async {
        let bootstrap = CheckBootstrap()
        let clock = CheckClock()
        let monitor = makeMonitor(bootstrap, clock: clock)

        // A sign-in's own bootstrap confirmed the session just now.
        monitor.recordConfirmation(accountID: "user_one")
        #expect(monitor.checkIfDue(accountID: "user_one", isCurrent: { true }) == nil)
        clock.advance(15 * 60 - 1)
        #expect(monitor.checkIfDue(accountID: "user_one", isCurrent: { true }) == nil)
        clock.advance(1)
        #expect(await check(monitor) == .confirmed(CheckBootstrap.identity("user_one")))
        #expect(bootstrap.tokens.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aConfirmationRecordedForAnotherAccountLeavesThisOneDue() async {
        let bootstrap = CheckBootstrap()
        let monitor = makeMonitor(bootstrap)

        monitor.recordConfirmation(accountID: "user_two")
        #expect(await check(monitor) == .confirmed(CheckBootstrap.identity("user_one")))
    }

    @Test(.timeLimit(.minutes(1))) func aTransientResultCountsTowardTheInterval() async {
        let bootstrap = CheckBootstrap()
        bootstrap.responses = [.failure(URLError(.notConnectedToInternet))]
        let clock = CheckClock()
        let monitor = makeMonitor(bootstrap, clock: clock)

        #expect(await check(monitor) == .unchanged)
        clock.advance(60)
        // Offline is not retried on every return to the app.
        #expect(monitor.checkIfDue(accountID: "user_one", isCurrent: { true }) == nil)
        clock.advance(15 * 60)
        #expect(await check(monitor) == .confirmed(CheckBootstrap.identity("user_one")))
    }

    @Test(.timeLimit(.minutes(1))) func anotherAccountIsDueAtOnce() async {
        let bootstrap = CheckBootstrap()
        bootstrap.responses = [.identity("user_one"), .identity("user_two")]
        let monitor = makeMonitor(bootstrap)

        #expect(await check(monitor, accountID: "user_one") == .confirmed(CheckBootstrap.identity("user_one")))
        #expect(await check(monitor, accountID: "user_two") == .confirmed(CheckBootstrap.identity("user_two")))
    }

    @Test(.timeLimit(.minutes(1))) func onlyOneCheckIsInFlight() async {
        let bootstrap = CheckBootstrap()
        bootstrap.holdNext = true
        let monitor = makeMonitor(bootstrap)

        let first = monitor.checkIfDue(accountID: "user_one", isCurrent: { true })
        #expect(first != nil)
        await bootstrap.waitForHeld()
        #expect(monitor.checkIfDue(accountID: "user_one", isCurrent: { true }) == nil)
        bootstrap.release()
        #expect(await first?.value == .confirmed(CheckBootstrap.identity("user_one")))
        #expect(bootstrap.tokens.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aCheckWhoseCallerStoppedBeingCurrentEndsUnchangedAndDoesNotCount() async {
        let bootstrap = CheckBootstrap()
        bootstrap.holdNext = true
        let monitor = makeMonitor(bootstrap)
        var current = true

        let task = monitor.checkIfDue(accountID: "user_one", isCurrent: { current })
        await bootstrap.waitForHeld()
        current = false
        bootstrap.release()

        #expect(await task?.value == .unchanged)
        // Superseded taught nothing, so the next visit to Home checks again.
        #expect(await check(monitor) == .confirmed(CheckBootstrap.identity("user_one")))
    }

    @Test(.timeLimit(.minutes(1))) func aLateTransientFailureForAnAccountNoLongerOpenDoesNotCount() async {
        let bootstrap = CheckBootstrap()
        bootstrap.holdNext = true
        bootstrap.responses = [.failure(URLError(.notConnectedToInternet))]
        let monitor = makeMonitor(bootstrap)
        var current = true

        let task = monitor.checkIfDue(accountID: "user_one", isCurrent: { current })
        await bootstrap.waitForHeld()
        // user_one's Home is gone and user_two signed in, confirming its session.
        current = false
        monitor.recordConfirmation(accountID: "user_two")
        bootstrap.release()
        #expect(await task?.value == .unchanged)

        // user_one's late failure didn't replace user_two's confirmation, and doesn't count for user_one either.
        #expect(monitor.checkIfDue(accountID: "user_two", isCurrent: { true }) == nil)
        #expect(await check(monitor, accountID: "user_one") == .confirmed(CheckBootstrap.identity("user_one")))
    }

    @Test(.timeLimit(.minutes(1))) func anEndedSessionDoesNotCountTowardTheInterval() async {
        let bootstrap = CheckBootstrap()
        bootstrap.responses = [.failure(ServerAuthError.unauthorized), .failure(ServerAuthError.unauthorized)]
        let monitor = makeMonitor(bootstrap)

        #expect(await check(monitor) == .ended(.serverRejected))
        // Signing in again as the same account checks again on its Home, with no wait.
        #expect(await check(monitor) == .confirmed(CheckBootstrap.identity("user_one")))
    }

    // MARK: Terminal results, and only these

    @Test(.timeLimit(.minutes(1))) func workOSRefusingTheRefreshEndsTheSession() async {
        let bootstrap = CheckBootstrap()
        bootstrap.responses = [.failure(ServerAuthError.unauthorized)]
        let auth = CheckAuth()
        auth.refreshFailure = ServerAuthError.unauthorized
        let monitor = makeMonitor(bootstrap, auth: auth)

        #expect(await check(monitor) == .ended(.refreshRejected))
        #expect(auth.refreshCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func theServerRefusingAFreshlyRefreshedTokenEndsTheSession() async {
        let bootstrap = CheckBootstrap()
        bootstrap.responses = [.failure(ServerAuthError.unauthorized), .failure(ServerAuthError.unauthorized)]
        let auth = CheckAuth()
        let sessions = CheckSessions(saved: saved)
        let monitor = makeMonitor(bootstrap, auth: auth, sessions: sessions)

        #expect(await check(monitor) == .ended(.serverRejected))
        #expect(bootstrap.tokens == ["access", "new-access"])
        // The rotated tokens were saved: a refresh token is spent once.
        #expect(sessions.saved?.accessToken == "new-access")
    }

    @Test(.timeLimit(.minutes(1))) func aSuccessfulRefreshAfterA401IsFine() async {
        let bootstrap = CheckBootstrap()
        bootstrap.responses = [.failure(ServerAuthError.unauthorized)]
        let auth = CheckAuth()
        let monitor = makeMonitor(bootstrap, auth: auth)

        #expect(await check(monitor) == .confirmed(CheckBootstrap.identity("user_one")))
        #expect(auth.refreshCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func anotherAccountConfirmedForTheSessionEndsIt() async {
        let bootstrap = CheckBootstrap()
        bootstrap.responses = [.identity("user_two")]
        let monitor = makeMonitor(bootstrap)

        #expect(await check(monitor, accountID: "user_one") == .ended(.accountChanged))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        TransientCase.offline, .timedOut, .serverUnavailable, .refreshUnavailable, .keychainLoad, .keychainInstallation,
        .status(400), .status(403), .status(404), .status(408), .status(409), .status(429), .status(500), .status(503),
    ])
    func transientFailuresChangeNothing(_ failure: TransientCase) async {
        let bootstrap = CheckBootstrap()
        let auth = CheckAuth()
        let sessions = CheckSessions(saved: saved)
        let installations = CheckInstallation()
        switch failure {
        case .offline: bootstrap.responses = [.failure(URLError(.notConnectedToInternet))]
        case .timedOut: bootstrap.responses = [.failure(URLError(.timedOut))]
        case .serverUnavailable: bootstrap.responses = [.failure(BootstrapError.unavailable)]
        case .refreshUnavailable:
            bootstrap.responses = [.failure(ServerAuthError.unauthorized)]
            auth.refreshFailure = BootstrapError.unavailable
        case .keychainLoad: sessions.failLoad = true
        case .keychainInstallation: installations.fail = true
        case let .status(code): bootstrap.responses = [.failure(HTTPBootstrapClient.failure(statusCode: code)!)]
        }
        let monitor = makeMonitor(bootstrap, auth: auth, sessions: sessions, installations: installations)

        #expect(await check(monitor) == .unchanged)
    }

    @Test(.timeLimit(.minutes(1))) func noSavedSessionChangesNothingAndCallsNoServer() async {
        let bootstrap = CheckBootstrap()
        let monitor = makeMonitor(bootstrap, sessions: CheckSessions(saved: nil))

        #expect(await check(monitor) == .unchanged)
        #expect(bootstrap.tokens.isEmpty)
    }

    @Test func eachEndReasonHasItsOwnLogCode() {
        #expect(DiagnosticLog.Code(SessionMonitor.EndReason.refreshRejected).rawValue == "session_ended_refresh_rejected")
        #expect(DiagnosticLog.Code(SessionMonitor.EndReason.serverRejected).rawValue == "session_ended_server_rejected")
        #expect(DiagnosticLog.Code(SessionMonitor.EndReason.accountChanged).rawValue == "session_ended_account_changed")
    }

    @Test func everyOutcomeIsSortedAsTheSpecSays() {
        let identity = CheckBootstrap.identity("user_one")
        #expect(SessionMonitor.classify(.confirmed(identity), accountID: "user_one") == .confirmed(identity))
        #expect(SessionMonitor.classify(.confirmed(identity), accountID: "user_two") == .ended(.accountChanged))
        #expect(SessionMonitor.classify(.rejected, accountID: "user_one") == .ended(.refreshRejected))
        #expect(SessionMonitor.classify(.serverRejected, accountID: "user_one") == .ended(.serverRejected))
        for outcome: AuthSession.Outcome in [.unavailable, .requestRefused, .cancelled, .noSession, .superseded] {
            #expect(SessionMonitor.classify(outcome, accountID: "user_one") == .unchanged, "\(outcome)")
        }
    }

    // MARK: Bootstrap status codes

    @Test func onlyA401SpeaksAboutTheSessionAnd5xxIsUnavailable() {
        #expect(HTTPBootstrapClient.failure(statusCode: 200) == nil)
        #expect(HTTPBootstrapClient.failure(statusCode: 401) as? ServerAuthError == .unauthorized)
        for code in [500, 502, 503, 504] {
            #expect(HTTPBootstrapClient.failure(statusCode: code) as? BootstrapError == .unavailable, "\(code)")
        }
        // Everything below 500 that isn't 200 or 401 was `rejected` before ISA-42; it is now `refused`, which sign-in
        // still shows as Sign in again.
        for code in [204, 302, 400, 403, 404, 408, 409, 413, 415, 429] {
            #expect(HTTPBootstrapClient.failure(statusCode: code) as? BootstrapError == .refused, "\(code)")
        }
    }
}

enum TransientCase: CustomTestStringConvertible, Sendable {
    case offline, timedOut, serverUnavailable, refreshUnavailable, keychainLoad, keychainInstallation
    case status(Int)
    var testDescription: String {
        if case let .status(code) = self { return "HTTP \(code)" }
        return "\(self)"
    }
}

/// ISA-42 through the root coordinator: when Home checks the session, what a terminal or transient result does, and
/// that sign-in itself behaves as before.
@MainActor
struct SessionCheckFlowTests {
    /// A coordinator over the real local setup in a temporary folder, with a monitor sharing its AuthSession.
    @MainActor private final class Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa42-root-\(UUID().uuidString)", isDirectory: true)
        let credentials = CheckCredentials()
        let clock = CheckClock()
        let auth = CheckAuth()
        let sessions = CheckSessions(saved: nil)
        let bootstrap = CheckBootstrap()
        let modules = CheckModules()
        lazy var setup = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: CheckHasher())
        lazy var log = DiagnosticLog(directory: root.appendingPathComponent("Diagnostics", isDirectory: true))
        let presentations = CheckPresentations()
        let recovery = CheckRecoveryClient()
        let serverLogout = RecordingServerLogout()
        private(set) var coordinator: RootCoordinator!

        init(monitor: Bool = true) { coordinator = makeCoordinator(monitor: monitor) }

        /// A fresh process over the same disk, Keychain, and server: what a relaunch sees.
        func makeCoordinator(monitor: Bool = true) -> RootCoordinator {
            let session = AuthSession(auth: auth, sessions: sessions, installations: CheckInstallation(), bootstrap: bootstrap, serverLogout: serverLogout)
            let clock = clock
            let made = RootCoordinator(authSession: session, setup: setup, modules: modules, presentations: presentations, pinRecoveryServices: PINRecoveryServices(client: recovery, installations: CheckInstallation()), sessionMonitor: monitor ? SessionMonitor(authSession: session, now: { clock.now }) : nil, log: log, now: { clock.now })
            presentations.state = { [weak made] in made?.state }
            coordinator = made
            return made
        }

        /// Signs in as a new account, creates its PIN, and waits for the check Home starts (if one is due).
        func createAccountAndReachHome() async {
            await coordinator.signIn()
            await coordinator.submitPIN("004286")
            await coordinator.submitPIN("004286")
            #expect(coordinator.state.isHome)
            await coordinator.waitForSessionCheck()
        }

        /// Signs in, then lets the interval pass before Home opens, so the first Home checks the session again.
        func signInWithTheCheckDueOnHome() async {
            await coordinator.signIn()
            clock.advance(SessionMonitor.defaultInterval)
        }

        func remembered() async -> [RememberedAccountSummary] { (try? await setup.rememberedAccounts()) ?? [] }

        /// Everything in the diagnostic log, app-wide or for any account, as raw text.
        func logText() -> String {
            let directory = root.appendingPathComponent("Diagnostics", isDirectory: true)
            return ["log-1.jsonl", "log-0.jsonl"].compactMap { try? String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8) }.joined()
        }
    }

    // MARK: When Home checks

    @Test(.timeLimit(.minutes(1))) func theSignInsOwnBootstrapCountsSoTheFirstHomeMakesNoSecondCall() async {
        let harness = Harness()
        await harness.createAccountAndReachHome()
        let coordinator = harness.coordinator!

        // Only the sign-in's bootstrap: it confirmed the session moments ago.
        #expect(harness.bootstrap.tokens.count == 1)
        #expect(coordinator.state.isHome)
        #expect(coordinator.sessionEndedNotice == nil)

        harness.clock.advance(15 * 60 - 1)
        coordinator.willEnterForeground()
        await coordinator.waitForSessionCheck()
        #expect(harness.bootstrap.tokens.count == 1)

        harness.clock.advance(1)
        coordinator.willEnterForeground()
        await coordinator.waitForSessionCheck()
        #expect(harness.bootstrap.tokens.count == 2)
        #expect(coordinator.state.isHome)
    }

    @Test(.timeLimit(.minutes(1))) func aColdLaunchBootstrapCountsToo() async {
        let harness = Harness()
        // A saved session with no ready local account (setup never finished): the launch confirms it online.
        harness.sessions.saved = AuthTokens(accessToken: "access", refreshToken: "refresh")
        harness.sessions.accountID = "user_one"
        await harness.coordinator.restore()
        #expect(harness.coordinator.state.isPINCreation)
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.submitPIN("004286")
        #expect(harness.coordinator.state.isHome)
        await harness.coordinator.waitForSessionCheck()

        #expect(harness.bootstrap.tokens.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func reachingHomeWithTheIntervalOverChecksOnceAndAFineSessionChangesNothing() async {
        let harness = Harness()
        await harness.signInWithTheCheckDueOnHome()
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.waitForSessionCheck()

        // One bootstrap for the sign-in, one for the check Home started.
        #expect(harness.bootstrap.tokens.count == 2)
        #expect(harness.coordinator.state.isHome)
        #expect(harness.coordinator.sessionEndedNotice == nil)
    }

    @Test(.timeLimit(.minutes(1))) func returningToTheAppOnHomeChecksOnlyOnceTheIntervalHasPassed() async {
        let harness = Harness()
        await harness.createAccountAndReachHome()
        let coordinator = harness.coordinator!

        harness.clock.advance(10 * 60)
        coordinator.willEnterForeground()
        await coordinator.waitForSessionCheck()
        #expect(harness.bootstrap.tokens.count == 1)

        harness.clock.advance(5 * 60)
        coordinator.willEnterForeground()
        await coordinator.waitForSessionCheck()
        #expect(harness.bootstrap.tokens.count == 2)
        #expect(coordinator.state.isHome)
    }

    @Test(.timeLimit(.minutes(1))) func neverWhileLockedOrUnlockingOnlyOnceHomeIsBack() async {
        let harness = Harness()
        await harness.createAccountAndReachHome()
        let requestsBefore = harness.bootstrap.tokens.count

        // A cold launch with a saved session opens the gate with no network call.
        let relaunched = harness.makeCoordinator()
        await relaunched.restore()
        #expect(relaunched.state.isLocked)
        relaunched.willEnterForeground()
        await relaunched.waitForSessionCheck()
        #expect(harness.bootstrap.tokens.count == requestsBefore)

        await relaunched.submitUnlockPIN("004286")
        #expect(relaunched.state.isHome)
        await relaunched.waitForSessionCheck()
        #expect(harness.bootstrap.tokens.count == requestsBefore + 1)
        // A return that locks checks nothing either, even with the interval over.
        harness.clock.advance(16 * 60)
        relaunched.didEnterBackground()
        relaunched.willEnterForeground()
        #expect(relaunched.state.isLocked)
        await relaunched.waitForSessionCheck()
        #expect(harness.bootstrap.tokens.count == requestsBefore + 1)
    }

    @Test(.timeLimit(.minutes(1))) func noMonitorMeansNoCheck() async {
        let harness = Harness(monitor: false)
        await harness.createAccountAndReachHome()
        #expect(harness.bootstrap.tokens.count == 1)
    }

    // MARK: Results that arrive too late

    @Test(.timeLimit(.minutes(1))) func aResultArrivingAfterALockIsDroppedAndTheNewHomeChecksAgain() async {
        let harness = Harness()
        await harness.signInWithTheCheckDueOnHome()
        harness.bootstrap.holdNext = true
        // Two 401s for the held check, two more for the check the new Home runs once it is dropped.
        harness.bootstrap.responses = Array(repeating: .failure(ServerAuthError.unauthorized), count: 4)
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.submitPIN("004286")
        let coordinator = harness.coordinator!
        await harness.bootstrap.waitForHeld()

        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        #expect(coordinator.state.isLocked)
        // The new Home asks while the old check is still out, so the monitor starts none.
        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state.isHome)
        #expect(harness.bootstrap.tokens.count == 2)
        harness.bootstrap.release()
        await coordinator.waitForSessionCheck()

        // The old result is never applied to the new Home, but it isn't lost either: the new Home checks for itself
        // (sign-in, held check and its retry, the new check and its retry).
        #expect(harness.bootstrap.tokens.count == 5)
        #expect(coordinator.state == .signInRequired)
        #expect(coordinator.sessionEndedNotice == "Your session ended. Sign in again.")
        #expect(harness.modules.stops == 1)
    }

    /// Forgot PIN (ISA-41) and the session check never meet at the gate: a check never starts there, and one still out
    /// when the gate came up is dropped, so recovery goes on undisturbed. The session found ended wins on the Home that
    /// recovery opens: the person goes to sign-in, and the new PIN is kept for the next unlock.
    @Test(.timeLimit(.minutes(1))) func aCheckOutWhenTheGateCameUpLeavesRecoveryAloneAndTheNextHomeEndsTheSession() async throws {
        let harness = Harness()
        await harness.signInWithTheCheckDueOnHome()
        harness.bootstrap.holdNext = true
        // Enough 401s for the held check and its retry, then for the check of the Home that recovery opens.
        harness.bootstrap.responses = Array(repeating: .failure(ServerAuthError.unauthorized), count: 4)
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.submitPIN("004286")
        let coordinator = harness.coordinator!
        await harness.bootstrap.waitForHeld()

        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        guard case let .locked(workspaceID, _) = coordinator.state else {
            Issue.record("Expected the gate; got \(coordinator.state)")
            return
        }
        coordinator.startPINRecovery()
        let flow = try #require(coordinator.pinRecovery)
        await flow.sendCode()
        await flow.submitCode("123456")
        harness.bootstrap.release()
        await coordinator.waitForSessionCheck()

        #expect(coordinator.pinRecovery === flow, "The late result never reaches the gate")
        #expect(coordinator.state.isLocked)
        #expect(coordinator.sessionEndedNotice == nil)
        #expect(flow.step == .newPIN(message: nil))

        flow.submitNewPIN("111111")
        await flow.submitConfirmPIN("111111")
        await coordinator.waitForSessionCheck()

        #expect(coordinator.state == .signInRequired)
        #expect(coordinator.sessionEndedNotice == "Your session ended. Sign in again.")
        #expect(coordinator.pinRecovery == nil)
        #expect(try await harness.setup.unlock(accountID: "user_one", workspaceID: workspaceID, pin: "111111") == .unlocked, "The new PIN is kept")
    }

    @Test(.timeLimit(.minutes(1))) func aResultArrivingAfterASignOutIsIgnored() async {
        let harness = Harness()
        await harness.signInWithTheCheckDueOnHome()
        harness.bootstrap.holdNext = true
        harness.bootstrap.responses = [.failure(ServerAuthError.unauthorized), .failure(ServerAuthError.unauthorized)]
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.submitPIN("004286")
        let coordinator = harness.coordinator!
        await harness.bootstrap.waitForHeld()

        await coordinator.signOut(eraseData: false)
        #expect(coordinator.state == .signedOut)
        #expect(harness.serverLogout.callCount == 1, "A sign-out the person chose logs out on the server")
        harness.bootstrap.release()
        await coordinator.waitForSessionCheck()

        #expect(coordinator.state == .signedOut)
        #expect(coordinator.sessionEndedNotice == nil)
        // The 401 met no saved session, so nothing was refreshed or saved for the session that was ended.
        #expect(harness.auth.refreshCount == 0)
        #expect(harness.sessions.saved == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aResultArrivingAfterAnotherAccountSignedInIsIgnored() async {
        let harness = Harness()
        await harness.signInWithTheCheckDueOnHome()
        harness.bootstrap.holdNext = true
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.submitPIN("004286")
        let coordinator = harness.coordinator!
        await harness.bootstrap.waitForHeld()

        await coordinator.signOut(eraseData: false)
        harness.bootstrap.responses = [.identity("user_two")]
        await coordinator.signIn()
        #expect(coordinator.state.isPINCreation, "user_two is a new account")
        let pinCreation = coordinator.state
        let userTwoTokens = harness.sessions.saved
        #expect(userTwoTokens?.accessToken == "access-2")
        // The held check now ends terminally, but it was user_one's and Home is gone.
        harness.bootstrap.responses = [.failure(ServerAuthError.unauthorized), .failure(ServerAuthError.unauthorized)]
        harness.bootstrap.release()
        await coordinator.waitForSessionCheck()

        #expect(coordinator.state == pinCreation)
        #expect(coordinator.sessionEndedNotice == nil)
        // user_one's stale 401 spent none of user_two's refresh token and replaced none of its tokens.
        #expect(harness.auth.refreshCount == 0)
        #expect(harness.sessions.saved == userTwoTokens, "user_two's session is untouched")
    }

    // MARK: A terminal result

    @Test(.timeLimit(.minutes(1)), arguments: [TerminalCase.refreshRejected, .serverRejected, .accountChanged])
    func aConfirmedEndSignsOutKeepingDataAndTheSameAccountUnlocksWithItsPIN(_ terminal: TerminalCase) async {
        let harness = Harness()
        await harness.signInWithTheCheckDueOnHome()
        switch terminal {
        case .refreshRejected:
            harness.bootstrap.responses = [.failure(ServerAuthError.unauthorized)]
            harness.auth.refreshFailure = ServerAuthError.unauthorized
        case .serverRejected:
            harness.bootstrap.responses = [.failure(ServerAuthError.unauthorized), .failure(ServerAuthError.unauthorized)]
        case .accountChanged:
            harness.bootstrap.responses = [.identity("user_two")]
        }
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.submitPIN("004286")
        let coordinator = harness.coordinator!
        let workspaceID = harness.modules.started.first
        await coordinator.waitForSessionCheck()

        #expect(coordinator.state == .signInRequired)
        #expect(coordinator.sessionEndedNotice == "Your session ended. Sign in again.")
        // The ISA-31 keep-data sign-out: modules stopped through the leave funnel, the session gone, the data kept.
        #expect(harness.modules.stops == 1)
        #expect(harness.sessions.saved == nil && harness.sessions.accountID == nil)
        #expect(await harness.remembered().map(\.accountID) == ["user_one"])
        #expect(harness.credentials.count == 1)
        // An alert or share sheet over Home is closed in the same update that leaves it, as a lock does (ISA-32), so
        // nothing stays over "Sign in again".
        #expect(harness.presentations.statesAtDismissal == [.signingOut])
        // ISA-44: the session is already over, so no server logout (it would only spend a refresh).
        #expect(harness.serverLogout.callCount == 0)

        // One typed entry for the account's Diagnostics, naming why; no account ID, email, or token in the file.
        let entries = await harness.log.recent(minimumLevel: .debug, limit: 10, workspaceID: workspaceID)
        #expect(entries.map(\.code) == [DiagnosticLog.Code(terminal.reason).rawValue])
        #expect(entries.first?.category == .session)
        #expect(entries.first?.level == .warning)
        #expect(entries.first?.workspaceID == workspaceID)
        let text = harness.logText()
        // The token values (`access-1`, `new-refresh`), not the bare word: the code itself may say "refresh".
        for secret in ["user_one", "user_two", "@", "access-", "refresh-", "new-access", "new-refresh"] {
            #expect(!text.contains(secret), "\(secret)")
        }

        harness.auth.refreshFailure = nil
        let requestsBefore = harness.bootstrap.tokens.count
        await coordinator.signIn()
        #expect(coordinator.sessionEndedNotice == nil)
        #expect(coordinator.state.isLocked, "The same account asks for its existing PIN")
        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state.isHome)
        #expect(harness.modules.started == [workspaceID, workspaceID].compactMap { $0 })
        // The new sign-in's bootstrap confirmed the session, so the new Home doesn't check it again.
        await coordinator.waitForSessionCheck()
        #expect(harness.bootstrap.tokens.count == requestsBefore + 1)
        #expect(coordinator.state.isHome)
    }

    // MARK: A transient result

    @Test(.timeLimit(.minutes(1)), arguments: [TransientCase.offline, .timedOut, .serverUnavailable, .refreshUnavailable, .status(400), .status(404), .status(429), .status(503)])
    func aTransientFailureLeavesHomeAsItIs(_ failure: TransientCase) async {
        let harness = Harness()
        await harness.signInWithTheCheckDueOnHome()
        switch failure {
        case .refreshUnavailable:
            harness.bootstrap.responses = [.failure(ServerAuthError.unauthorized)]
            harness.auth.refreshFailure = BootstrapError.unavailable
        case let .status(code): harness.bootstrap.responses = [.failure(HTTPBootstrapClient.failure(statusCode: code)!)]
        case .timedOut: harness.bootstrap.responses = [.failure(URLError(.timedOut))]
        case .serverUnavailable: harness.bootstrap.responses = [.failure(BootstrapError.unavailable)]
        default: harness.bootstrap.responses = [.failure(URLError(.notConnectedToInternet))]
        }
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.waitForSessionCheck()

        #expect(harness.coordinator.state.isHome)
        #expect(harness.coordinator.sessionEndedNotice == nil)
        #expect(harness.modules.stops == 0)
        #expect(harness.sessions.saved != nil)
        // Nothing ended, so nothing is logged or closed.
        #expect(harness.logText().isEmpty)
        #expect(harness.presentations.statesAtDismissal.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func anEndedSessionWhoseSignOutFailedIsNotLoggedAsEnded() async {
        let harness = Harness()
        await harness.signInWithTheCheckDueOnHome()
        harness.bootstrap.responses = [.failure(ServerAuthError.unauthorized), .failure(ServerAuthError.unauthorized)]
        harness.sessions.failClear = true
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.submitPIN("004286")
        await harness.coordinator.waitForSessionCheck()

        // The session couldn't be forgotten, so the account wasn't signed out: the setup error shows instead.
        #expect(harness.coordinator.state == .localSetupError)
        #expect(harness.logText().isEmpty)
    }

    // MARK: Email backfill

    @Test(.timeLimit(.minutes(1))) func aConfirmedCheckSavesTheEmailForAnAccountRestoredFromASavedSession() async {
        let harness = Harness()
        // An account set up before the server sent emails: none saved.
        harness.bootstrap.responses = [.identity("user_one", email: nil), .identity("user_one", email: nil)]
        await harness.createAccountAndReachHome()
        #expect(await harness.setup.savedEmail(accountID: "user_one") == nil)

        let relaunched = harness.makeCoordinator()
        await relaunched.restore()
        harness.bootstrap.responses = [.identity("user_one", email: "one@example.com")]
        await relaunched.submitUnlockPIN("004286")
        await relaunched.waitForSessionCheck()

        #expect(await harness.setup.savedEmail(accountID: "user_one") == "one@example.com")
        #expect(relaunched.signedInLabel == "one@example.com")
        #expect(relaunched.state.isHome)
    }

    // MARK: Sign-in is unchanged

    @Test(.timeLimit(.minutes(1)), arguments: [204, 302, 400, 403, 404, 408, 409, 429])
    func aRefusedBootstrapStillAsksSignInToStartAgain(_ code: Int) async {
        let harness = Harness()
        harness.bootstrap.responses = [.failure(HTTPBootstrapClient.failure(statusCode: code)!)]
        await harness.coordinator.signIn()
        #expect(harness.coordinator.state == .signInRequired)
        // The ordinary sign-in screen text, not the session-ended notice.
        #expect(harness.coordinator.sessionEndedNotice == nil)

        harness.bootstrap.responses = [.failure(HTTPBootstrapClient.failure(statusCode: code)!)]
        await harness.coordinator.retryBootstrap()
        #expect(harness.coordinator.state == .signInRequired)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [500, 503])
    func aServerErrorDuringSignInStillOffersRetry(_ code: Int) async {
        let harness = Harness()
        harness.bootstrap.responses = [.failure(HTTPBootstrapClient.failure(statusCode: code)!)]
        await harness.coordinator.signIn()
        #expect(harness.coordinator.state == .recoverableError)
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedRefreshDuringSignInStillAsksForSignIn() async {
        let harness = Harness()
        harness.bootstrap.responses = [.failure(ServerAuthError.unauthorized)]
        harness.auth.refreshFailure = ServerAuthError.unauthorized
        await harness.coordinator.signIn()
        #expect(harness.coordinator.state == .signInRequired)
        #expect(harness.coordinator.sessionEndedNotice == nil)
    }
}

enum TerminalCase: Sendable {
    case refreshRejected, serverRejected, accountChanged

    var reason: SessionMonitor.EndReason {
        switch self {
        case .refreshRejected: .refreshRejected
        case .serverRejected: .serverRejected
        case .accountChanged: .accountChanged
        }
    }
}

private extension RootCoordinator.State {
    var isHome: Bool { if case .home = self { true } else { false } }
    var isLocked: Bool { if case .locked = self { true } else { false } }
    var isPINCreation: Bool { if case .pinCreation = self { true } else { false } }
}

// MARK: Fakes

@MainActor private final class CheckClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// Records the coordinator's state at each dismissal, so a test sees it happened in the same update as the change.
@MainActor private final class CheckPresentations: PresentationDismissing {
    var state: () -> RootCoordinator.State? = { nil }
    private(set) var statesAtDismissal: [RootCoordinator.State?] = []
    func dismissAll() { statesAtDismissal.append(state()) }
}

@MainActor private final class CheckAuth: AuthProvider {
    var refreshCount = 0
    var refreshFailure: Error?
    private var signIns = 0

    /// Different tokens for every sign-in, so a stale request can't pass for the current session's.
    func signIn() async throws -> AuthTokens {
        signIns += 1
        return AuthTokens(accessToken: "access-\(signIns)", refreshToken: "refresh-\(signIns)")
    }

    func refresh(_ token: String) async throws -> AuthTokens {
        refreshCount += 1
        if let refreshFailure { throw refreshFailure }
        return AuthTokens(accessToken: "new-access", refreshToken: "new-refresh")
    }
}

@MainActor private final class CheckSessions: SessionStore {
    var saved: AuthTokens?
    var accountID: String?
    var failLoad = false
    var failClear = false

    init(saved: AuthTokens?) { self.saved = saved }

    func save(_ tokens: AuthTokens) async throws { saved = tokens }
    func load() async throws -> AuthTokens? {
        if failLoad { throw URLError(.cannotOpenFile) }
        return saved
    }
    func saveAccountID(_ accountID: String?) async throws { self.accountID = accountID }
    func loadAccountID() async throws -> String? { accountID }
    func clear() async throws {
        if failClear { throw URLError(.cannotRemoveFile) }
        saved = nil
        accountID = nil
    }
}

/// Forgot PIN without a server: every start succeeds, and only 123456 verifies.
@MainActor private final class CheckRecoveryClient: PINRecoveryClient {
    func start(installationID: String) async throws -> PINRecoveryChallenge {
        PINRecoveryChallenge(challengeID: "01ARZ3NDEKTSV4RRFFQ69G5FAW", expiresAt: Date(timeIntervalSince1970: 1_800_000_600))
    }

    func verify(installationID: String, challengeID: String, code: String) async throws {
        guard code == "123456" else { throw PINRecoveryError.invalidCode }
    }
}

@MainActor private final class CheckInstallation: InstallationStore {
    var fail = false
    func installationID() async throws -> String {
        if fail { throw URLError(.cannotOpenFile) }
        return "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    }
}

/// Answers each request from `responses` in order, then confirms `user_one` with an email.
@MainActor private final class CheckBootstrap: BootstrapClient {
    enum Response {
        case identity(String, email: String? = "one@example.com")
        case failure(Error)
    }

    static func identity(_ accountID: String, email: String? = "one@example.com") -> BootstrapIdentity {
        BootstrapIdentity(accountID: accountID, deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", email: email)
    }

    var responses: [Response] = []
    private(set) var tokens: [String] = []
    /// The next request waits until `release()`.
    var holdNext = false
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiter: CheckedContinuation<Void, Never>?

    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity {
        tokens.append(accessToken)
        if holdNext {
            holdNext = false
            await withCheckedContinuation { continuation in
                held = continuation
                heldWaiter?.resume()
                heldWaiter = nil
            }
        }
        let response = responses.isEmpty ? .identity("user_one") : responses.removeFirst()
        switch response {
        case let .identity(accountID, email): return Self.identity(accountID, email: email)
        case let .failure(error): throw error
        }
    }

    func waitForHeld() async {
        if held != nil { return }
        await withCheckedContinuation { heldWaiter = $0 }
    }

    func release() {
        held?.resume()
        held = nil
    }
}

@MainActor private final class CheckModules: ModuleStartHook {
    var started: [String] = []
    var stops = 0
    func startModules(accountID: String, workspaceID: String) async { started.append(workspaceID) }
    func stopModules() async { stops += 1 }
    func accountSignedOut(workspaceID: String, erased: Bool) async {}
    func cleanUpExternalData(accountID: String, workspaceID: String) async {}
}

/// Fast, and accepts only the PIN it was created with.
private nonisolated struct CheckHasher: PINHashing {
    func create(pin: String, workspaceID: String, createdAtMilliseconds: Int64) throws -> PINCredential {
        PINCredential(version: 1, workspaceID: workspaceID, salt: Data(repeating: 0x41, count: 32), rounds: PBKDF2PINHasher.minimumRounds, derivedVerifier: Self.verifier(pin), createdAtMilliseconds: createdAtMilliseconds)
    }

    func matches(pin: String, credential: PINCredential) throws -> Bool { credential.derivedVerifier == Self.verifier(pin) }

    private static func verifier(_ pin: String) -> Data {
        var bytes = Array(pin.utf8)
        bytes += [UInt8](repeating: 0x42, count: 32 - bytes.count)
        return Data(bytes)
    }
}

private nonisolated final class CheckCredentials: PINCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: PINCredential] = [:]
    var count: Int { lock.withLock { values.count } }

    func load(workspaceID: String) throws -> PINCredential? { lock.withLock { values[workspaceID] } }
    func add(_ credential: PINCredential) throws {
        try lock.withLock {
            guard values[credential.workspaceID] == nil else { throw LocalSetupError.credentialAlreadyExists }
            values[credential.workspaceID] = credential
        }
    }
    func replace(_ credential: PINCredential) throws { lock.withLock { values[credential.workspaceID] = credential } }
    func remove(workspaceID: String) throws { lock.withLock { values[workspaceID] = nil } }
}
