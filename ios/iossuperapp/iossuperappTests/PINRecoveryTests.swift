import Foundation
import GRDB
import Synchronization
import Testing
@testable import iossuperapp

// MARK: The URLSession adapter

@MainActor @Suite(.timeLimit(.minutes(1)))
struct HTTPPINRecoveryClientTests {
    private static let installationID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    private static let challengeID = "01ARZ3NDEKTSV4RRFFQ69G5FAW"

    @Test func startPostsTheInstallationWithTheBearerAndDecodesTheChallenge() async throws {
        let server = RecoveryFakeServer()
        server.responses = [(200, #"{"data":{"challenge_id":"01arz3ndektsv4rrffq69g5faw","expires_at":"2026-10-02T12:10:00Z"},"meta":{"request_id":"r"}}"#, nil)]
        let client = HTTPPINRecoveryClient(authSession: Self.session(), apiURL: URL(string: "https://api.example.com")!, send: server.send)

        let challenge = try await client.start(installationID: Self.installationID.lowercased())

        #expect(challenge == PINRecoveryChallenge(challengeID: Self.challengeID, expiresAt: Date(timeIntervalSince1970: 1_790_943_000)))
        let request = try #require(server.requests.first)
        #expect(request.url?.absoluteString == "https://api.example.com/v1/pin-recovery/start")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer access")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String] == ["installation_id": Self.installationID])
    }

    @Test func verifySendsTheChallengeAndCodeAndNeedsVerifiedTrue() async throws {
        let server = RecoveryFakeServer()
        server.responses = [(200, #"{"data":{"verified":true}}"#, nil), (200, #"{"data":{"verified":false}}"#, nil)]
        let client = HTTPPINRecoveryClient(authSession: Self.session(), apiURL: URL(string: "https://api.example.com")!, send: server.send)

        try await client.verify(installationID: Self.installationID, challengeID: Self.challengeID, code: "042917")
        await #expect(throws: PINRecoveryError.unavailable) {
            try await client.verify(installationID: Self.installationID, challengeID: Self.challengeID, code: "042917")
        }
        #expect(server.requests.first?.url?.path == "/v1/pin-recovery/verify")
        #expect(try JSONSerialization.jsonObject(with: server.requests.first?.httpBody ?? Data()) as? [String: String] == ["installation_id": Self.installationID, "challenge_id": Self.challengeID, "code": "042917"])
    }

    @Test(arguments: [
        (422, "recovery_invalid_code", PINRecoveryError.invalidCode),
        (410, "recovery_attempts_exhausted", .attemptsExhausted),
        (410, "recovery_expired", .expired),
        (404, "recovery_no_challenge", .noChallenge),
        (429, "recovery_rate_limited", .rateLimited(retryAfterSeconds: 1800)),
        (503, "recovery_email_unavailable", .emailUnavailable),
        (503, "recovery_delivery_failed", .deliveryFailed),
        (503, "recovery_unavailable", .unavailable),
        (503, "service_unavailable", .unavailable),
        (400, "invalid_request", .invalidRequest),
        (403, "installation_not_bound", .installationNotBound),
        (500, "internal_error", .unavailable),
        (415, "unsupported_media_type", .invalidRequest),
    ])
    func everyServerErrorCodeMapsToItsCase(status: Int, code: String, expected: PINRecoveryError) async {
        let server = RecoveryFakeServer()
        server.responses = [(status, #"{"error":{"code":"\#(code)","message":"m"},"meta":{"request_id":"r"}}"#, status == 429 ? "1800" : nil)]
        let client = HTTPPINRecoveryClient(authSession: Self.session(), apiURL: URL(string: "https://api.example.com")!, send: server.send)

        await #expect(throws: expected) {
            try await client.verify(installationID: Self.installationID, challengeID: Self.challengeID, code: "042917")
        }
        #expect(server.requests.count == 1, "Only a 401 is retried")
    }

    @Test func aBodyWithoutAKnownCodeFallsBackToTheStatus() {
        #expect(HTTPPINRecoveryClient.error(status: 429, body: Data("{}".utf8), retryAfter: "12") == .rateLimited(retryAfterSeconds: 12))
        #expect(HTTPPINRecoveryClient.error(status: 502, body: Data("<html>".utf8), retryAfter: nil) == .unavailable)
        #expect(HTTPPINRecoveryClient.error(status: 418, body: Data(), retryAfter: nil) == .invalidRequest)
    }

    @Test func retryAfterIsWholeSecondsOrNothing() {
        #expect(HTTPPINRecoveryClient.retryAfterSeconds(" 90 ") == 90)
        #expect(HTTPPINRecoveryClient.retryAfterSeconds(nil) == nil)
        #expect(HTTPPINRecoveryClient.retryAfterSeconds("Wed, 21 Oct 2026 07:28:00 GMT") == nil)
        #expect(HTTPPINRecoveryClient.retryAfterSeconds("-5") == nil)
    }

    @Test func a401RefreshesOnceAndRetriesWithTheRotatedToken() async throws {
        let server = RecoveryFakeServer()
        server.responses = [(401, "{}", nil), (200, #"{"data":{"verified":true}}"#, nil)]
        let auth = RecoveryStubAuth()
        let client = HTTPPINRecoveryClient(authSession: Self.session(auth: auth), apiURL: URL(string: "https://api.example.com")!, send: server.send)

        try await client.verify(installationID: Self.installationID, challengeID: Self.challengeID, code: "042917")

        #expect(auth.refreshCount == 1)
        #expect(server.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer access", "Bearer rotated"])
    }

    @Test func a401AfterTheRefreshIsServerRejected() async {
        let server = RecoveryFakeServer()
        server.responses = [(401, "{}", nil), (401, "{}", nil)]
        let auth = RecoveryStubAuth()
        let client = HTTPPINRecoveryClient(authSession: Self.session(auth: auth), apiURL: URL(string: "https://api.example.com")!, send: server.send)

        await #expect(throws: PINRecoveryError.serverRejected) { _ = try await client.start(installationID: Self.installationID) }
        #expect(auth.refreshCount == 1)
    }

    @Test func aRefusedRefreshOrNoSavedSessionMeansTheSessionEnded() async {
        let server = RecoveryFakeServer()
        server.responses = [(401, "{}", nil)]
        let auth = RecoveryStubAuth()
        auth.rejectRefresh = true
        let refused = HTTPPINRecoveryClient(authSession: Self.session(auth: auth), apiURL: URL(string: "https://api.example.com")!, send: server.send)
        await #expect(throws: PINRecoveryError.sessionEnded) { _ = try await refused.start(installationID: Self.installationID) }

        let signedOut = HTTPPINRecoveryClient(authSession: Self.session(tokens: nil), apiURL: URL(string: "https://api.example.com")!, send: server.send)
        await #expect(throws: PINRecoveryError.sessionEnded) { _ = try await signedOut.start(installationID: Self.installationID) }
        #expect(server.requests.count == 1, "Nothing is sent without a session")
    }

    @Test func aNetworkFailureIsUnavailable() async {
        let server = RecoveryFakeServer()
        server.failure = URLError(.notConnectedToInternet)
        let client = HTTPPINRecoveryClient(authSession: Self.session(), apiURL: URL(string: "https://api.example.com")!, send: server.send)
        await #expect(throws: PINRecoveryError.unavailable) { _ = try await client.start(installationID: Self.installationID) }
    }

    private static func session(auth: RecoveryStubAuth? = nil, tokens: AuthTokens? = AuthTokens(accessToken: "access", refreshToken: "refresh")) -> AuthSession {
        let sessions = RecoveryStubSessions()
        sessions.tokens = tokens
        return AuthSession(auth: auth ?? RecoveryStubAuth(), sessions: sessions, installations: RecoveryStubInstallations(), bootstrap: RecoveryStubBootstrap())
    }
}

// MARK: The flow

@MainActor @Suite(.timeLimit(.minutes(1)))
struct PINRecoveryFlowTests {
    @Test(.timeLimit(.minutes(1))) func aNewFlowAsksFirstAndSendsNothingUntilConfirmed() async {
        let client = ScriptedRecoveryClient()
        let flow = Self.flow(client, email: "person@example.com")

        #expect(flow.step == .confirmSend)
        #expect(flow.email == "person@example.com")
        #expect(client.calls == 0, "Opening Forgot PIN spends none of the account's codes")

        await flow.sendCode()
        #expect(client.calls == 1)
        #expect(flow.step == .enterCode(message: nil), "The first code is not announced as new")
    }

    @Test(.timeLimit(.minutes(1))) func cancellingAtTheConfirmStepCallsNothing() async {
        let client = ScriptedRecoveryClient()
        let flow = Self.flow(client)

        flow.cancel()

        #expect(client.calls == 0)
        #expect(flow.step == .confirmSend)
    }

    @Test(.timeLimit(.minutes(1))) func aSecondSendWhileOneIsInFlightSpendsNoSecondCode() async {
        let client = ScriptedRecoveryClient()
        client.holdStarts = true
        let flow = Self.flow(client)
        let sending = Task { await flow.sendCode() }
        await client.waitForHeldCall()

        await flow.sendCode()
        client.releaseCall()
        await sending.value

        #expect(client.calls == 1)
        #expect(flow.step == .enterCode(message: nil), "The first send still lands")
    }

    @Test func happyPathSendsVerifiesAndHandsOverTheConfirmedPIN() async {
        let client = ScriptedRecoveryClient()
        var completed: [String] = []
        let flow = Self.flow(client) { completed.append($0) }

        await flow.sendCode()
        #expect(flow.step == .enterCode(message: nil))
        #expect(flow.codeExpiresAt != nil)
        await flow.submitCode(" 123456 ")
        #expect(flow.step == .newPIN(message: nil))
        flow.submitNewPIN("111111")
        #expect(flow.step == .confirmPIN(message: nil))
        await flow.submitConfirmPIN("111111")

        #expect(flow.step == .done)
        #expect(completed == ["111111"])
        #expect(client.verifications == [VerifyCall(installationID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", challengeID: "CHALLENGE1", code: "123456")])
    }

    @Test func aWrongCodeStaysOnTheCodeStepAndAMalformedOneIsNeverSent() async {
        let client = ScriptedRecoveryClient()
        let flow = Self.flow(client)
        await flow.sendCode()

        await flow.submitCode("12345a")
        #expect(flow.step == .enterCode(message: "Enter the six-digit code from the email."))
        #expect(client.verifications.isEmpty)

        await flow.submitCode("000000")
        #expect(flow.step == .enterCode(message: "That code is incorrect. Check the email and try again."))
        await flow.submitCode("123456")
        #expect(flow.step == .newPIN(message: nil))
    }

    @Test(arguments: [
        (PINRecoveryError.attemptsExhausted, PINRecoveryFlow.Step.failed(message: "Too many incorrect codes. Send a new code.")),
        (.expired, .failed(message: "This code has expired. Send a new code.")),
        (.noChallenge, .failed(message: "This code is no longer valid. Send a new code.")),
        (.invalidRequest, .failed(message: "Something went wrong. Send a new code.")),
        (.unavailable, .failed(message: "PIN recovery is not available right now. Check your connection and try again.")),
        (.serverRejected, .failed(message: "The server could not verify this session. Try again later.")),
        (.sessionEnded, .signInRequired(message: "Your session has ended. Sign in first, then enter your PIN or choose Forgot PIN.")),
        (.installationNotBound, .signInRequired(message: "This iPhone is no longer registered to your account. Sign in again, then choose Forgot PIN.")),
    ])
    func everyVerifyErrorShowsItsStep(error: PINRecoveryError, expected: PINRecoveryFlow.Step) async {
        let client = ScriptedRecoveryClient()
        client.verifyErrors = [error]
        let flow = Self.flow(client)
        await flow.sendCode()
        await flow.submitCode("123456")
        #expect(flow.step == expected)
    }

    @Test(arguments: [
        (PINRecoveryError.rateLimited(retryAfterSeconds: 1800), PINRecoveryFlow.Step.failed(message: "Too many codes were requested. Try again in 30 minutes.")),
        (.rateLimited(retryAfterSeconds: 45), .failed(message: "Too many codes were requested. Try again in 45 seconds.")),
        (.rateLimited(retryAfterSeconds: 7_200), .failed(message: "Too many codes were requested. Try again in 2 hours.")),
        (.rateLimited(retryAfterSeconds: nil), .failed(message: "Too many codes were requested. Try again later.")),
        (.emailUnavailable, .failed(message: "Your account email can't be used for recovery right now. Try again later.")),
        (.deliveryFailed, .failed(message: "The code could not be emailed. Send a new code.")),
        (.unavailable, .failed(message: "PIN recovery is not available right now. Check your connection and try again.")),
        (.sessionEnded, .signInRequired(message: "Your session has ended. Sign in first, then enter your PIN or choose Forgot PIN.")),
    ])
    func everyStartErrorShowsItsStep(error: PINRecoveryError, expected: PINRecoveryFlow.Step) async {
        let client = ScriptedRecoveryClient()
        client.startErrors = [error]
        let flow = Self.flow(client)
        await flow.sendCode()
        #expect(flow.step == expected)
    }

    @Test func aNewCodeReplacesTheOldOneAndARefusedResendKeepsTheCodeAlreadySent() async {
        let client = ScriptedRecoveryClient()
        let flow = Self.flow(client)
        await flow.sendCode()
        await flow.sendCode()
        #expect(flow.step == .enterCode(message: "We sent a new code."))

        client.startErrors = [.rateLimited(retryAfterSeconds: 600)]
        await flow.sendCode()
        #expect(flow.step == .enterCode(message: "Too many codes were requested. Try again in 10 minutes."))
        await flow.submitCode("123456")
        #expect(client.verifications.map(\.challengeID) == ["CHALLENGE2"], "The newest code's challenge is the one checked")
    }

    @Test func afterAnExhaustedCodeOnlyANewCodeLeadsBackToEnteringOne() async {
        let client = ScriptedRecoveryClient()
        client.verifyErrors = [.attemptsExhausted]
        let flow = Self.flow(client)
        await flow.sendCode()
        await flow.submitCode("999999")
        client.startErrors = [.rateLimited(retryAfterSeconds: 60)]
        await flow.sendCode()
        #expect(flow.step == .failed(message: "Too many codes were requested. Try again in 1 minute."))
        await flow.sendCode()
        #expect(flow.step == .enterCode(message: "We sent a new code."))
    }

    @Test func mismatchedPINsGoBackToTheFirstEntryAndNothingIsSaved() async {
        let client = ScriptedRecoveryClient()
        var completed: [String] = []
        let flow = Self.flow(client) { completed.append($0) }
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("12345")
        #expect(flow.step == .newPIN(message: "Enter exactly six digits."))
        flow.submitNewPIN("111111")
        await flow.submitConfirmPIN("222222")
        #expect(flow.step == .newPIN(message: "PINs did not match. Enter a new PIN again."))
        #expect(completed.isEmpty)
    }

    @Test func aPINThatCannotBeSavedAsksForANewCode() async {
        let flow = Self.flow(ScriptedRecoveryClient()) { _ in throw LocalSetupError.damagedWorkspace }
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")
        await flow.submitConfirmPIN("111111")
        #expect(flow.step == .failed(message: "Your new PIN could not be saved. Send a new code to try again."))
    }

    @Test func cancellingMakesAnAnswerStillInFlightChangeNothing() async {
        let client = ScriptedRecoveryClient()
        client.holdStarts = true
        let flow = Self.flow(client)
        let sending = Task { await flow.sendCode() }
        await client.waitForHeldCall()
        flow.cancel()
        client.releaseCall()
        await sending.value
        #expect(flow.step == .sending)
        #expect(flow.codeExpiresAt == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aLateVerifyAfterCancelChangesNothing() async {
        let client = ScriptedRecoveryClient()
        let flow = Self.flow(client)
        await flow.sendCode()
        client.holdVerifies = true
        let verifying = Task { await flow.submitCode("123456") }
        await client.waitForHeldCall()

        flow.cancel()
        client.releaseCall()
        await verifying.value

        #expect(flow.step == .verifying, "The server's yes arrives after cancel and opens no new-PIN step")
        flow.submitNewPIN("111111")
        #expect(flow.step == .verifying)
    }

    @Test(.timeLimit(.minutes(1))) func aSecondCodeSubmitWhileOneIsVerifyingIsIgnored() async {
        let client = ScriptedRecoveryClient()
        let flow = Self.flow(client)
        await flow.sendCode()
        client.holdVerifies = true
        let verifying = Task { await flow.submitCode("123456") }
        await client.waitForHeldCall()

        await flow.submitCode("123456")
        client.releaseCall()
        await verifying.value

        #expect(client.calls == 2, "One start, one verify")
        #expect(client.verifications.count == 1)
        #expect(flow.step == .newPIN(message: nil))
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledFlowNeverSendsVerifiesOrSaves() async {
        let client = ScriptedRecoveryClient()
        var completed: [String] = []
        let atCode = Self.flow(client)
        await atCode.sendCode()
        atCode.cancel()
        await atCode.sendCode()
        await atCode.submitCode("123456")
        #expect(client.calls == 1, "Only the start before cancel")

        let atPIN = Self.flow(client) { completed.append($0) }
        await atPIN.sendCode()
        await atPIN.submitCode("123456")
        atPIN.cancel()
        atPIN.submitNewPIN("111111")
        #expect(atPIN.step == .newPIN(message: nil))

        let atConfirm = Self.flow(client) { completed.append($0) }
        await atConfirm.sendCode()
        await atConfirm.submitCode("123456")
        atConfirm.submitNewPIN("111111")
        atConfirm.cancel()
        await atConfirm.submitConfirmPIN("111111")
        #expect(atConfirm.step == .confirmPIN(message: nil))
        #expect(completed.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aSessionForAnotherAccountAsksForSignInAndSendsNothing() async {
        let client = ScriptedRecoveryClient()
        let flow = Self.flow(client, sessionMatches: { .otherAccount })

        await flow.sendCode()

        #expect(flow.step == .signInRequired(message: "This iPhone is signed in to a different account. Sign in again, then choose Forgot PIN."))
        #expect(client.calls == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aSessionWhoseAccountCannotBeReadSaysTryAgainAndSendsNothing() async {
        let client = ScriptedRecoveryClient()
        let flow = Self.flow(client, sessionMatches: { .unknown })

        await flow.sendCode()

        #expect(flow.step == .failed(message: "PIN recovery is not available right now. Check your connection and try again."))
        #expect(client.calls == 0, "Still fails closed")
    }

    @Test(.timeLimit(.minutes(1))) func aPINSavedWithItsRetryStateKeptSaysItIsSaved() async {
        let flow = Self.flow(ScriptedRecoveryClient()) { _ in throw LocalSetupError.pinReplacedRetryStateKept }
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")
        await flow.submitConfirmPIN("111111")
        #expect(flow.step == .savedButLocked(message: "Your new PIN is saved. Use it on the PIN screen once any wait ends."))
    }

    @Test(.timeLimit(.minutes(1))) func aFailedSaveLogsOneTypedCodeAndNothingTyped() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("isa41-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        for (error, pin) in [(LocalSetupError.damagedWorkspace, "111111"), (.pinReplacedRetryStateKept, "222222")] {
            let flow = Self.flow(ScriptedRecoveryClient(), email: "person@example.com", log: log) { _ in throw error }
            await flow.sendCode()
            await flow.submitCode("123456")
            flow.submitNewPIN(pin)
            await flow.submitConfirmPIN(pin)
        }

        let entries = await log.recent(minimumLevel: .debug, limit: 10, workspaceID: RecoveryWorld.workspaceID)
        #expect(entries.map(\.code) == ["pin_replaced_retry_state_kept", "pin_recovery_save_failed"])
        #expect(entries.map(\.level) == [.warning, .error])
        #expect(entries.allSatisfy { $0.category == .setup && $0.workspaceID == RecoveryWorld.workspaceID })
        let written = try String(contentsOf: directory.appendingPathComponent("log-0.jsonl"), encoding: .utf8)
        for secret in ["111111", "222222", "123456", "person@example.com"] { #expect(!written.contains(secret)) }
    }

    private static func flow(_ client: ScriptedRecoveryClient, email: String? = nil, sessionMatches: @escaping () async -> PINRecoveryFlow.SessionMatch = { .matches }, log: DiagnosticLog? = nil, complete: @escaping (String) async throws -> Void = { _ in }) -> PINRecoveryFlow {
        PINRecoveryFlow(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, email: email, services: PINRecoveryServices(client: client, installations: RecoveryStubInstallations()), log: log, sessionMatches: sessionMatches) { _, pin in try await complete(pin) }
    }
}

// MARK: The coordinator with the real setup service

@MainActor @Suite(.timeLimit(.minutes(1)))
struct PINRecoveryCoordinatorTests {
    private static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    @Test func recoveryClearsALockoutKeepsTheDataAndOpensHome() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()
        for _ in 1...5 { await coordinator.submitUnlockPIN("999999") }
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: .lockedOut(retryAfterSeconds: 30)))

        coordinator.startPINRecovery()
        let flow = try #require(coordinator.pinRecovery)
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")
        await flow.submitConfirmPIN("111111")

        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(coordinator.pinRecovery == nil)
        #expect(world.modules.starts == 2, "Once at setup, once by this new process after recovery")
        #expect(try await world.setup.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID) == nil)
        #expect(try Data(contentsOf: world.moduleDataURL) == RecoveryWorld.moduleData, "Module data is untouched")
        #expect(try await world.setup.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .wrongPIN)
        #expect(try await world.setup.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "111111") == .unlocked)
    }

    @Test func aWorkspaceRunningBehindTheGateComesStraightBack() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.coordinator
        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))

        coordinator.startPINRecovery()
        let flow = try #require(coordinator.pinRecovery)
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")
        await flow.submitConfirmPIN("111111")

        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(world.modules.starts == 1, "Not started a second time")
        #expect(world.modules.stops == 0)
    }

    @Test(.timeLimit(.minutes(1))) func forgotPINAsksBeforeSendingANamedCode() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()

        coordinator.startPINRecovery()

        let flow = try #require(coordinator.pinRecovery)
        #expect(flow.step == .confirmSend)
        #expect(flow.email == "person@example.com", "The saved account email is named on the confirm step")
        #expect(world.client.calls == 0, "A stray tap on Forgot PIN? spends none of the 3 codes an hour")
    }

    @Test(.timeLimit(.minutes(1))) func cancelAtTheConfirmStepNeverCallsTheClient() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()

        coordinator.startPINRecovery()
        coordinator.cancelPINRecovery()

        #expect(coordinator.pinRecovery == nil)
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(world.client.calls == 0)
    }

    @Test func cancelReturnsToTheGateWithNothingChanged() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()
        coordinator.startPINRecovery()
        let flow = try #require(coordinator.pinRecovery)
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")

        coordinator.cancelPINRecovery()

        #expect(coordinator.pinRecovery == nil)
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state == .home(workspaceID: Self.workspaceID), "The old PIN still opens it")
    }

    @Test func anEndedSessionAsksForSignInFirstAndThenReturnsToTheGate() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()
        // The session ends while the gate is up (for example, WorkOS refused it elsewhere).
        world.sessions.tokens = nil

        coordinator.startPINRecovery()
        await coordinator.pinRecovery?.sendCode()
        #expect(coordinator.pinRecovery?.step == .signInRequired(message: "Your session has ended. Sign in first, then enter your PIN or choose Forgot PIN."))
        #expect(world.client.starts == 0, "No code is requested without a session")

        await coordinator.signInForPINRecovery()

        #expect(coordinator.pinRecovery == nil)
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(coordinator.accountMismatchNotice == nil)
        coordinator.startPINRecovery()
        #expect(coordinator.pinRecovery?.step == .confirmSend)
        await coordinator.pinRecovery?.sendCode()
        #expect(coordinator.pinRecovery?.step == .enterCode(message: nil))
    }

    @Test func leavingTheGateDropsTheFlowAndALaterPINEntryChangesNothing() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()
        coordinator.startPINRecovery()
        let flow = try #require(coordinator.pinRecovery)
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")

        await coordinator.signOut(eraseData: false)
        #expect(coordinator.pinRecovery == nil)
        await flow.submitConfirmPIN("111111")

        #expect(coordinator.state == .signedOut)
        #expect(world.modules.starts == 1, "Only the first setup started modules")
        #expect(try await world.setup.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked, "The old PIN is kept")
    }

    @Test(.timeLimit(.minutes(1))) func aSessionForAnotherAccountNeverSendsACodeOrReplacesThePIN() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()
        let mismatch = PINRecoveryFlow.Step.signInRequired(message: "This iPhone is signed in to a different account. Sign in again, then choose Forgot PIN.")

        // Before the code is sent.
        world.sessions.accountID = "user_other"
        coordinator.startPINRecovery()
        await coordinator.pinRecovery?.sendCode()
        #expect(coordinator.pinRecovery?.step == mismatch)
        #expect(world.client.calls == 0)

        // Before the PIN is replaced.
        coordinator.cancelPINRecovery()
        world.sessions.accountID = "user_server"
        coordinator.startPINRecovery()
        let flow = try #require(coordinator.pinRecovery)
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")
        world.sessions.accountID = "user_other"
        await flow.submitConfirmPIN("111111")

        #expect(flow.step == mismatch)
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(try await world.setup.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked, "The old PIN is kept")
    }

    enum UnknownBinding: CaseIterable { case readFails, missing }

    @Test(.timeLimit(.minutes(1)), arguments: UnknownBinding.allCases)
    func aSessionWhoseAccountIsUnknownSaysTryAgainAndNeverSendsOrReplaces(_ binding: UnknownBinding) async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()
        let unavailable = PINRecoveryFlow.Step.failed(message: "PIN recovery is not available right now. Check your connection and try again.")
        func makeUnknown() {
            switch binding {
            case .readFails: world.sessions.failAccountLoad = true
            case .missing: world.sessions.accountID = nil
            }
        }
        func makeKnown() {
            world.sessions.failAccountLoad = false
            world.sessions.accountID = "user_server"
        }

        // Before the code is sent.
        makeUnknown()
        coordinator.startPINRecovery()
        await coordinator.pinRecovery?.sendCode()
        #expect(coordinator.pinRecovery?.step == unavailable)
        #expect(world.client.calls == 0)

        // Before the PIN is replaced.
        coordinator.cancelPINRecovery()
        makeKnown()
        coordinator.startPINRecovery()
        let flow = try #require(coordinator.pinRecovery)
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")
        makeUnknown()
        await flow.submitConfirmPIN("111111")

        #expect(flow.step == unavailable)
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(try await world.setup.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked, "The old PIN is kept")
    }

    @Test(.timeLimit(.minutes(1))) func cancellingTheRecoverySignInFromAnAutoLockedHomeReturnsToTheGateWithModulesStopped() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.coordinator
        coordinator.didEnterBackground()
        coordinator.willEnterForeground()
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil))
        #expect(world.modules.stops == 0, "The lock keeps the modules running")
        world.sessions.tokens = nil
        coordinator.startPINRecovery()
        await coordinator.pinRecovery?.sendCode()
        world.auth.cancelSignIn = true

        await coordinator.signInForPINRecovery()

        // Accepted: as for any sign-in, the workspace was left as soon as sign-in began.
        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil), "The same gate")
        #expect(world.modules.stops == 1)
        await coordinator.submitUnlockPIN("004286")
        #expect(coordinator.state == .home(workspaceID: Self.workspaceID))
        #expect(world.modules.starts == 2, "The unlock starts the workspace again")
    }

    @Test(.timeLimit(.minutes(1))) func aSaveWithTheCoordinatorGoneNeverShowsDone() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        weak var gone: RootCoordinator?
        let flow: PINRecoveryFlow
        do {
            let coordinator = world.restartedCoordinator()
            await coordinator.restore()
            coordinator.startPINRecovery()
            flow = try #require(coordinator.pinRecovery)
            gone = coordinator
        }
        #expect(gone == nil, "Only the flow is left")
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")
        await flow.submitConfirmPIN("111111")

        #expect(flow.step != .done)
        #expect(try await world.setup.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked, "Nothing was saved")
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedRefreshDuringStartAsksForSignIn() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let server = RecoveryFakeServer()
        server.responses = [(401, "{}", nil)]
        world.auth.rejectRefresh = true
        let coordinator = world.restartedCoordinator(recoveryClient: { HTTPPINRecoveryClient(authSession: $0, apiURL: URL(string: "https://api.example.com")!, send: server.send) })
        await coordinator.restore()

        coordinator.startPINRecovery()
        await coordinator.pinRecovery?.sendCode()

        #expect(coordinator.pinRecovery?.step == .signInRequired(message: "Your session has ended. Sign in first, then enter your PIN or choose Forgot PIN."))
        #expect(world.auth.refreshCount == 1, "Tokens were saved; WorkOS refused their refresh")
        #expect(server.requests.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingTheSignInFromRecoveryReturnsToTheGate() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()
        for _ in 1...5 { await coordinator.submitUnlockPIN("999999") }
        world.sessions.tokens = nil
        coordinator.startPINRecovery()
        await coordinator.pinRecovery?.sendCode()
        world.auth.cancelSignIn = true

        await coordinator.signInForPINRecovery()

        guard case .locked(Self.workspaceID, .lockedOut) = coordinator.state else {
            Issue.record("Expected the same gate, lockout included; got \(coordinator.state)")
            return
        }
        #expect(coordinator.pinRecovery == nil)
    }

    @Test(.timeLimit(.minutes(1))) func signingInFromRecoveryAsAnotherAccountSaysSoAndKeepsThisPIN() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let coordinator = world.restartedCoordinator()
        await coordinator.restore()
        world.sessions.tokens = nil
        coordinator.startPINRecovery()
        await coordinator.pinRecovery?.sendCode()
        world.bootstrap.accountID = "user_other"

        await coordinator.signInForPINRecovery()

        #expect(coordinator.accountMismatchNotice != nil)
        #expect(coordinator.pinRecovery == nil)
        guard case .pinCreation = coordinator.state else {
            Issue.record("The other account is new on this iPhone, so it creates its own PIN; got \(coordinator.state)")
            return
        }
        #expect(try await world.setup.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked, "The first account's PIN is untouched")
    }

    @Test(.timeLimit(.minutes(1))) func aPINSavedByAFlowThatWasReplacedOpensNothing() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let holding = HoldingReplaceSetup(base: world.setup)
        let coordinator = world.restartedCoordinator(setup: holding)
        await coordinator.restore()
        coordinator.startPINRecovery()
        let first = try #require(coordinator.pinRecovery)
        await first.sendCode()
        await first.submitCode("123456")
        first.submitNewPIN("111111")
        let saving = Task { await first.submitConfirmPIN("111111") }
        await holding.waitForHeldReplace()

        // The gate stays up, but a new flow takes over.
        coordinator.cancelPINRecovery()
        coordinator.startPINRecovery()
        let second = try #require(coordinator.pinRecovery)
        await holding.releaseReplace()
        await saving.value

        #expect(coordinator.state == .locked(workspaceID: Self.workspaceID, feedback: nil), "Only the current flow may open the workspace")
        #expect(coordinator.pinRecovery === second)
        #expect(world.modules.starts == 1)
        #expect(try await world.setup.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "111111") == .unlocked, "The proven, chosen PIN is kept")
    }

    @Test func aPINBeingSavedAsTheGateGoesIsKeptButOpensNothing() async throws {
        let world = try await RecoveryWorld.ready()
        defer { world.tearDown() }
        let holding = HoldingReplaceSetup(base: world.setup)
        let coordinator = world.restartedCoordinator(setup: holding)
        await coordinator.restore()
        coordinator.startPINRecovery()
        let flow = try #require(coordinator.pinRecovery)
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("111111")
        let saving = Task { await flow.submitConfirmPIN("111111") }
        await holding.waitForHeldReplace()

        await coordinator.signOut(eraseData: false)
        await holding.releaseReplace()
        await saving.value

        #expect(coordinator.state == .signedOut)
        #expect(world.modules.starts == 1, "Nothing opened after the gate went")
        #expect(try await world.setup.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "111111") == .unlocked, "The proven, chosen PIN is kept")
    }
}

/// The real setup service, except that `replacePIN` waits for `releaseReplace()` before it runs.
private actor HoldingReplaceSetup: LocalSetupServicing {
    let base: LocalAccountSetupService
    private var held: CheckedContinuation<Void, Never>?
    private var heldWaiter: CheckedContinuation<Void, Never>?

    init(base: LocalAccountSetupService) { self.base = base }

    func waitForHeldReplace() async {
        if held != nil { return }
        await withCheckedContinuation { heldWaiter = $0 }
    }

    func releaseReplace() {
        held?.resume()
        held = nil
    }

    func replacePIN(accountID: String, workspaceID: String, pin: String) async throws {
        await withCheckedContinuation { continuation in
            held = continuation
            heldWaiter?.resume()
            heldWaiter = nil
        }
        try await base.replacePIN(accountID: accountID, workspaceID: workspaceID, pin: pin)
    }

    func prepare(accountID: String, email: String?) async throws -> LocalSetupStatus { try await base.prepare(accountID: accountID, email: email) }
    func createPIN(accountID: String, workspaceID: String, pin: String) async throws { try await base.createPIN(accountID: accountID, workspaceID: workspaceID, pin: pin) }
    func rememberedAccount(accountID: String) async throws -> RememberedAccount? { try await base.rememberedAccount(accountID: accountID) }
    func lockoutRemaining(accountID: String, workspaceID: String) async throws -> Int64? { try await base.lockoutRemaining(accountID: accountID, workspaceID: workspaceID) }
    func unlock(accountID: String, workspaceID: String, pin: String) async throws -> PINUnlockResult { try await base.unlock(accountID: accountID, workspaceID: workspaceID, pin: pin) }
    func openWorkspace(accountID: String, workspaceID: String) async throws { try await base.openWorkspace(accountID: accountID, workspaceID: workspaceID) }
    func hasShellBackup(accountID: String, workspaceID: String) async -> Bool { await base.hasShellBackup(accountID: accountID, workspaceID: workspaceID) }
    func restoreShellBackup(accountID: String, workspaceID: String) async throws { try await base.restoreShellBackup(accountID: accountID, workspaceID: workspaceID) }
    func autoLock(accountID: String, workspaceID: String) async throws -> AutoLock { try await base.autoLock(accountID: accountID, workspaceID: workspaceID) }
    func setAutoLock(_ value: AutoLock, accountID: String, workspaceID: String) async throws { try await base.setAutoLock(value, accountID: accountID, workspaceID: workspaceID) }
    func rememberedAccounts() async throws -> [RememberedAccountSummary] { try await base.rememberedAccounts() }
    func savedEmail(accountID: String) async -> String? { await base.savedEmail(accountID: accountID) }
    func saveEmail(accountID: String, email: String?) async throws { try await base.saveEmail(accountID: accountID, email: email) }
    func eraseAccount(accountID: String, workspaceID: String) async throws { try await base.eraseAccount(accountID: accountID, workspaceID: workspaceID) }
}

// MARK: replacePIN in the setup service

struct ReplacePINTests {
    private static let start: Int64 = 1_800_000_000_000

    @Test(.timeLimit(.minutes(1))) func replacesOnlyThisAccountsVerifierAndRetryState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa41-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = UnlockTestClock(Self.start)
        let credentials = UnlockTestCredentials()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), nowMilliseconds: clock.read, bootClock: clock.boot)
        guard case let .needsPIN(one) = try await service.prepare(accountID: "user_one", email: nil),
              case let .needsPIN(two) = try await service.prepare(accountID: "user_two", email: nil) else {
            Issue.record("Each new account should need a first PIN")
            return
        }
        try await service.createPIN(accountID: "user_one", workspaceID: one, pin: "111111")
        try await service.createPIN(accountID: "user_two", workspaceID: two, pin: "222222")
        for workspaceID in [one, two] { try RecoveryWorld.moduleData.write(to: RecoveryWorld.moduleDataURL(root: root, workspaceID: workspaceID)) }
        let shellTwo = try Data(contentsOf: root.appendingPathComponent("Accounts/\(two)/shell.sqlite"))
        // Both accounts locked out.
        for (account, workspaceID) in [("user_one", one), ("user_two", two)] {
            for _ in 1...5 { _ = try await service.unlock(accountID: account, workspaceID: workspaceID, pin: "999999") }
        }
        let otherVerifier = try credentials.load(workspaceID: two)

        try await service.replacePIN(accountID: "user_one", workspaceID: one, pin: "333333")

        #expect(try await service.lockoutRemaining(accountID: "user_one", workspaceID: one) == nil)
        #expect(try await service.unlock(accountID: "user_one", workspaceID: one, pin: "333333") == .unlocked)
        #expect(try await service.unlock(accountID: "user_one", workspaceID: one, pin: "111111") == .wrongPIN)
        #expect(try credentials.load(workspaceID: two) == otherVerifier)
        #expect(try await service.lockoutRemaining(accountID: "user_two", workspaceID: two) == 30_000, "The other account stays locked out")
        #expect(try Data(contentsOf: root.appendingPathComponent("Accounts/\(two)/shell.sqlite")) == shellTwo)
        for workspaceID in [one, two] {
            #expect(try Data(contentsOf: RecoveryWorld.moduleDataURL(root: root, workspaceID: workspaceID)) == RecoveryWorld.moduleData)
        }
        try await service.openWorkspace(accountID: "user_one", workspaceID: one)
    }

    @Test(.timeLimit(.minutes(1))) func aCrashAfterTheNewVerifierLeavesTheNewPINValidAndTheLockoutInPlace() async throws {
        let (service, root, credentials) = try await Self.lockedOutService()
        defer { try? FileManager.default.removeItem(at: root) }
        credentials.throwAfterReplace = true

        await #expect(throws: LocalSetupError.invalidCredential) {
            try await service.replacePIN(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "333333")
        }

        // The verifier is written first, so the old PIN is already gone; the lockout is kept until it runs out.
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID) == 30_000)
        let saved = try #require(try credentials.load(workspaceID: RecoveryWorld.workspaceID))
        #expect(try UnlockTestHasher().matches(pin: "333333", credential: saved))
        credentials.throwAfterReplace = false
        try await service.replacePIN(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "333333")
        #expect(try await service.unlock(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "333333") == .unlocked)
    }

    @Test(.timeLimit(.minutes(1))) func aRegistryFailureAfterTheNewVerifierSaysThePINIsSavedAndKeepsTheLockout() async throws {
        let (service, root, credentials) = try await Self.lockedOutService()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = root.appendingPathComponent("global.sqlite").path
        // Fails only the retry-state delete, which runs after the Keychain write.
        try await DatabaseQueue(path: registry).write { db in
            try db.execute(sql: "CREATE TRIGGER fail_retry_reset BEFORE DELETE ON pin_retry_state BEGIN SELECT RAISE(ABORT, 'test'); END")
        }

        await #expect(throws: LocalSetupError.pinReplacedRetryStateKept) {
            try await service.replacePIN(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "333333")
        }

        let saved = try #require(try credentials.load(workspaceID: RecoveryWorld.workspaceID))
        #expect(try UnlockTestHasher().matches(pin: "333333", credential: saved), "The new PIN is the one saved")
        try await DatabaseQueue(path: registry).write { try $0.execute(sql: "DROP TRIGGER fail_retry_reset") }
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID) == 30_000)
    }

    @Test(.timeLimit(.minutes(1))) func aReadBackThatFailsAfterTheNewVerifierSaysThePINIsSaved() async throws {
        let (service, root, credentials) = try await Self.lockedOutService()
        defer { try? FileManager.default.removeItem(at: root) }
        credentials.loadsFailAfterReplace = true

        await #expect(throws: LocalSetupError.pinReplacedRetryStateKept) {
            try await service.replacePIN(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "333333")
        }

        let saved = try #require(credentials.stored(workspaceID: RecoveryWorld.workspaceID))
        #expect(try UnlockTestHasher().matches(pin: "333333", credential: saved))
    }

    @Test(.timeLimit(.minutes(1))) func refusesABadPINOrAnAccountThatIsNotThisWorkspacesAndChangesNothing() async throws {
        let (service, root, credentials) = try await Self.lockedOutService()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = try credentials.load(workspaceID: RecoveryWorld.workspaceID)

        await #expect(throws: LocalSetupError.invalidPIN) {
            try await service.replacePIN(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "12345")
        }
        await #expect(throws: LocalSetupError.damagedWorkspace) {
            try await service.replacePIN(accountID: "someone_else", workspaceID: RecoveryWorld.workspaceID, pin: "333333")
        }
        #expect(try credentials.load(workspaceID: RecoveryWorld.workspaceID) == before)
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID) == 30_000)
    }

    @Test(.timeLimit(.minutes(1))) func aMissingVerifierIsPutBack() async throws {
        let (service, root, credentials) = try await Self.lockedOutService()
        defer { try? FileManager.default.removeItem(at: root) }
        try credentials.remove(workspaceID: RecoveryWorld.workspaceID)

        try await service.replacePIN(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "333333")

        #expect(try await service.unlock(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "333333") == .unlocked)
    }

    private static func lockedOutService() async throws -> (LocalAccountSetupService, URL, UnlockTestCredentials) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa41-\(UUID().uuidString)", isDirectory: true)
        let clock = UnlockTestClock(start)
        let credentials = UnlockTestCredentials()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { RecoveryWorld.workspaceID }, nowMilliseconds: clock.read, bootClock: clock.boot)
        _ = try await service.prepare(accountID: "user_server", email: nil)
        try await service.createPIN(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "004286")
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: RecoveryWorld.workspaceID, pin: "999999") }
        return (service, root, credentials)
    }
}

// MARK: Test doubles

/// One account set up with the real setup service and a module data file in its folder, open on Home.
@MainActor private final class RecoveryWorld {
    nonisolated static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    nonisolated static let moduleData = Data("fixture count 7".utf8)

    let root: URL
    let credentials = UnlockTestCredentials()
    let setup: LocalAccountSetupService
    let sessions = RecoveryStubSessions()
    let auth = RecoveryStubAuth()
    let bootstrap = RecoveryStubBootstrap()
    let modules = RecoveryModuleSpy()
    let client = ScriptedRecoveryClient()
    let coordinator: RootCoordinator

    var moduleDataURL: URL { Self.moduleDataURL(root: root, workspaceID: Self.workspaceID) }

    nonisolated static func moduleDataURL(root: URL, workspaceID: String) -> URL {
        root.appendingPathComponent("Accounts/\(workspaceID)/module-data.bin")
    }

    private init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("isa41-\(UUID().uuidString)", isDirectory: true)
        let workspaceIDs = FirstWorkspaceIDThenNew()
        setup = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { try workspaceIDs.next() })
        coordinator = Self.makeCoordinator(sessions: sessions, auth: auth, bootstrap: bootstrap, setup: setup, modules: modules, client: client)
    }

    static func ready() async throws -> RecoveryWorld {
        let world = RecoveryWorld()
        await world.coordinator.signIn()
        await world.coordinator.submitPIN("004286")
        await world.coordinator.submitPIN("004286")
        try moduleData.write(to: world.moduleDataURL)
        return world
    }

    /// A new process over the same stores: the next `restore()` shows the gate with nothing running.
    /// `recoveryClient`, when set, builds the Forgot PIN client over this coordinator's own session (for the HTTP adapter).
    func restartedCoordinator(setup: (any LocalSetupServicing)? = nil, recoveryClient: ((AuthSession) -> any PINRecoveryClient)? = nil) -> RootCoordinator {
        Self.makeCoordinator(sessions: sessions, auth: auth, bootstrap: bootstrap, setup: setup ?? self.setup, modules: modules, client: client, recoveryClient: recoveryClient)
    }

    func tearDown() { try? FileManager.default.removeItem(at: root) }

    private static func makeCoordinator(sessions: RecoveryStubSessions, auth: RecoveryStubAuth, bootstrap: RecoveryStubBootstrap, setup: any LocalSetupServicing, modules: RecoveryModuleSpy, client: ScriptedRecoveryClient, recoveryClient: ((AuthSession) -> any PINRecoveryClient)? = nil) -> RootCoordinator {
        let installations = RecoveryStubInstallations()
        let authSession = AuthSession(auth: auth, sessions: sessions, installations: installations, bootstrap: bootstrap)
        // The scripted client asks the real session first, so an ended session reaches the flow as it would from the server adapter.
        client.authSession = authSession
        let used = recoveryClient?(authSession) ?? client
        return RootCoordinator(authSession: authSession, setup: setup, modules: modules, pinRecoveryServices: PINRecoveryServices(client: used, installations: installations))
    }
}

/// The first account gets `RecoveryWorld.workspaceID`; any later one (another account signing in) gets a new ULID.
private final class FirstWorkspaceIDThenNew: Sendable {
    private let issued = Mutex(false)

    func next() throws -> String {
        let first = issued.withLock { issued in
            defer { issued = true }
            return !issued
        }
        return first ? RecoveryWorld.workspaceID : try ULID.new()
    }
}

struct VerifyCall: Equatable {
    let installationID: String
    let challengeID: String
    let code: String
}

/// Starts hand out CHALLENGE1, CHALLENGE2, ...; only 123456 verifies. Queued errors win, in order.
@MainActor private final class ScriptedRecoveryClient: PINRecoveryClient {
    var startErrors: [PINRecoveryError] = []
    var verifyErrors: [PINRecoveryError] = []
    private(set) var starts = 0
    /// Every `start` or `verify` call, counted on entry, even one that then fails or waits.
    private(set) var calls = 0
    private(set) var verifications: [VerifyCall] = []
    /// When set, every call first checks that a session is saved, as the HTTP adapter's `authorizedRequest` does.
    var authSession: AuthSession?

    /// When set, each `start` (or `verify`) waits for `releaseCall()` before it answers.
    var holdStarts = false
    var holdVerifies = false
    private var heldCall: CheckedContinuation<Void, Never>?
    private var heldCallWaiter: CheckedContinuation<Void, Never>?

    func waitForHeldCall() async {
        if heldCall != nil { return }
        await withCheckedContinuation { heldCallWaiter = $0 }
    }

    func releaseCall() {
        heldCall?.resume()
        heldCall = nil
    }

    private func hold() async {
        await withCheckedContinuation { continuation in
            heldCall = continuation
            heldCallWaiter?.resume()
            heldCallWaiter = nil
        }
    }

    func start(installationID: String) async throws -> PINRecoveryChallenge {
        calls += 1
        if let authSession, try await authSession.hasSavedSession() == false { throw PINRecoveryError.sessionEnded }
        if holdStarts { await hold() }
        if !startErrors.isEmpty { throw startErrors.removeFirst() }
        starts += 1
        return PINRecoveryChallenge(challengeID: "CHALLENGE\(starts)", expiresAt: Date(timeIntervalSince1970: 1_800_000_600))
    }

    func verify(installationID: String, challengeID: String, code: String) async throws {
        calls += 1
        if let authSession, try await authSession.hasSavedSession() == false { throw PINRecoveryError.sessionEnded }
        if holdVerifies { await hold() }
        verifications.append(VerifyCall(installationID: installationID, challengeID: challengeID, code: code))
        if !verifyErrors.isEmpty { throw verifyErrors.removeFirst() }
        guard code == "123456" else { throw PINRecoveryError.invalidCode }
    }
}

/// Records each request and answers from `responses` in order: (status, body, Retry-After).
@MainActor private final class RecoveryFakeServer {
    var responses: [(Int, String, String?)] = []
    var failure: Error?
    private(set) var requests: [URLRequest] = []

    var send: HTTPPINRecoveryClient.Send {
        { [self] request in
            requests.append(request)
            if let failure { throw failure }
            let (status, body, retryAfter) = responses.removeFirst()
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: retryAfter.map { ["Retry-After": $0] })!
            return (Data(body.utf8), response)
        }
    }
}

@MainActor private final class RecoveryStubAuth: AuthProvider {
    var refreshCount = 0
    var rejectRefresh = false
    /// The person closes the WorkOS sheet.
    var cancelSignIn = false
    func signIn() async throws -> AuthTokens {
        if cancelSignIn { throw CancellationError() }
        return AuthTokens(accessToken: "access", refreshToken: "refresh")
    }
    func refresh(_ token: String) async throws -> AuthTokens {
        refreshCount += 1
        if rejectRefresh { throw ServerAuthError.unauthorized }
        return AuthTokens(accessToken: "rotated", refreshToken: "rotated-refresh")
    }
}

@MainActor private final class RecoveryStubSessions: SessionStore {
    var tokens: AuthTokens?
    var accountID: String?
    func save(_ tokens: AuthTokens) async throws { self.tokens = tokens }
    func load() async throws -> AuthTokens? { tokens }
    func saveAccountID(_ accountID: String?) async throws { self.accountID = accountID }
    /// Reading the account binding fails, like a Keychain error.
    var failAccountLoad = false
    func loadAccountID() async throws -> String? {
        if failAccountLoad { throw URLError(.cannotOpenFile) }
        return accountID
    }
    func clear() async throws {
        tokens = nil
        accountID = nil
    }
}

@MainActor private final class RecoveryStubInstallations: InstallationStore {
    func installationID() async throws -> String { "01ARZ3NDEKTSV4RRFFQ69G5FAV" }
}

@MainActor private final class RecoveryStubBootstrap: BootstrapClient {
    /// The account WorkOS signs in as.
    var accountID = "user_server"
    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity {
        BootstrapIdentity(accountID: accountID, deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", email: accountID == "user_server" ? "person@example.com" : nil)
    }
}

@MainActor private final class RecoveryModuleSpy: ModuleStartHook {
    private(set) var starts = 0
    private(set) var stops = 0
    func startModules(accountID: String, workspaceID: String) async { starts += 1 }
    func stopModules() async { stops += 1 }
    func accountSignedOut(workspaceID: String, erased: Bool) async {}
    func cleanUpExternalData(accountID: String, workspaceID: String) async {}
}
