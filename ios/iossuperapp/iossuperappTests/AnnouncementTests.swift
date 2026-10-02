import Foundation
import Testing
@testable import iossuperapp

/// ISA-59: the gate's errors, Forgot PIN's errors, and the session-ended and account-mismatch notices are spoken by
/// VoiceOver as they appear, once per appearance, and never carry what was typed. Driven through the real coordinator,
/// the real local setup service and the real Forgot PIN flow; only the announcer is a recording fake.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct AnnouncementTests {
    // MARK: The PIN gate

    @Test(.timeLimit(.minutes(1))) func aWrongPINAnnouncesTheOnScreenMessageExactlyOnce() async {
        let world = await AnnouncementWorld.lockedGate()
        defer { world.tearDown() }

        await world.coordinator.submitUnlockPIN("999999")

        #expect(world.announcer.messages == ["Incorrect PIN. Try again."])
        #expect(world.announcer.messages == [RootCoordinator.UnlockFeedback.wrongPIN.message], "VoiceOver hears what the screen shows")
    }

    @Test(.timeLimit(.minutes(1))) func twoWrongPINsInARowAnnounceEachTime() async {
        let world = await AnnouncementWorld.lockedGate()
        defer { world.tearDown() }

        await world.coordinator.submitUnlockPIN("999999")
        await world.coordinator.submitUnlockPIN("999998")

        // Same text both times, but each is a new answer to a new try.
        #expect(world.announcer.messages == ["Incorrect PIN. Try again.", "Incorrect PIN. Try again."])
    }

    @Test(.timeLimit(.minutes(1))) func aMalformedPINAnnouncesEveryTimeItIsSubmitted() async {
        let world = await AnnouncementWorld.lockedGate()
        defer { world.tearDown() }

        await world.coordinator.submitUnlockPIN("12345")
        await world.coordinator.submitUnlockPIN("12345")

        #expect(world.announcer.messages == ["Enter exactly six digits.", "Enter exactly six digits."])
    }

    @Test(.timeLimit(.minutes(1))) func aLockoutAnnouncesItsMessageAndItsCountdownStaysQuiet() async {
        let world = await AnnouncementWorld.lockedGate()
        defer { world.tearDown() }

        for _ in 1...5 { await world.coordinator.submitUnlockPIN("999999") }

        #expect(world.announcer.messages == Array(repeating: "Incorrect PIN. Try again.", count: 4) + ["Too many attempts. Try again in 30 seconds."])
        // The gate re-reading the lockout (its countdown) isn't news: the person already heard it.
        await world.coordinator.refreshLockout()
        #expect(world.announcer.messages.count == 5)
    }

    /// A relaunch onto a gate that is already locked out says so without the person moving focus to the message.
    @Test(.timeLimit(.minutes(1))) func aColdLaunchOntoALockedOutGateAnnouncesTheLockout() async {
        let world = await AnnouncementWorld.lockedGate()
        defer { world.tearDown() }
        for _ in 1...5 { await world.coordinator.submitUnlockPIN("999999") }

        let relaunched = world.relaunch()
        await relaunched.restore()

        let last = world.announcer.messages.last ?? ""
        #expect(last.hasPrefix("Too many attempts. Try again in "), "\(last)")
        #expect(world.announcer.messages.count == 6)
    }

    @Test(.timeLimit(.minutes(1))) func aCorrectPINOrAnOpenGateAnnouncesNothing() async {
        let world = await AnnouncementWorld.lockedGate()
        defer { world.tearDown() }

        await world.coordinator.submitUnlockPIN(AnnouncementWorld.pin)

        #expect(isHome(world.coordinator.state))
        #expect(world.announcer.messages.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func pinCreationAnnouncesAMismatchAndAMalformedPIN() async {
        let world = AnnouncementWorld()
        defer { world.tearDown() }
        await world.coordinator.signIn()

        await world.coordinator.submitPIN("1234")
        await world.coordinator.submitPIN("004286")
        await world.coordinator.submitPIN("004287")

        #expect(world.announcer.messages == ["Enter exactly six digits.", "PINs did not match. Try again."])
    }

    // MARK: Forgot PIN

    @Test(.timeLimit(.minutes(1))) func forgotPINAnnouncesEachErrorAndStatusAsItAppears() async throws {
        let world = await AnnouncementWorld.lockedGate()
        defer { world.tearDown() }
        world.coordinator.startPINRecovery()
        let flow = try #require(world.coordinator.pinRecovery)

        await flow.sendCode()
        #expect(world.announcer.messages.isEmpty, "The first code isn't news: the step itself asks for it")
        await flow.submitCode("12345a")
        await flow.submitCode("000000")
        await flow.submitCode("000000")
        await flow.sendCode()
        await flow.submitCode("123456")
        flow.submitNewPIN("551177")
        await flow.submitConfirmPIN("551178")

        #expect(world.announcer.messages == [
            "Enter the six-digit code from the email.",
            "That code is incorrect. Check the email and try again.",
            "That code is incorrect. Check the email and try again.",
            "We sent a new code.",
            "PINs did not match. Enter a new PIN again.",
        ])
    }

    @Test(.timeLimit(.minutes(1))) func forgotPINAnnouncesAFailureAndASignInRequest() async throws {
        let world = await AnnouncementWorld.lockedGate()
        defer { world.tearDown() }
        world.recovery.verifyErrors = [.unavailable]
        world.coordinator.startPINRecovery()
        let flow = try #require(world.coordinator.pinRecovery)
        await flow.sendCode()

        await flow.submitCode("123456")
        world.recovery.startErrors = [.sessionEnded]
        await flow.sendCode()

        #expect(world.announcer.messages == [
            PINRecoveryFlow.message(for: PINRecoveryError.unavailable),
            PINRecoveryFlow.message(for: PINRecoveryError.sessionEnded),
        ])
    }

    @Test(.timeLimit(.minutes(1))) func aFlowWithoutAnAnnouncerStillWorks() async {
        let flow = PINRecoveryFlow(accountID: "user_one", workspaceID: AnnouncementWorld.workspaceID, services: PINRecoveryServices(client: AnnounceRecoveryClient(), installations: AnnounceInstallation()), sessionMatches: { .matches }, complete: { _, _ in })
        await flow.sendCode()
        await flow.submitCode("000000")
        #expect(flow.step == .enterCode(message: "That code is incorrect. Check the email and try again."))
    }

    // MARK: Notices shown without focus

    @Test(.timeLimit(.minutes(1))) func anEndedSessionAnnouncesItsNoticeOnce() async {
        let world = AnnouncementWorld()
        defer { world.tearDown() }
        await world.coordinator.signIn()
        // The first Home after the interval checks the session, and the server refuses it for good.
        world.clock.advance(SessionMonitor.defaultInterval)
        world.auth.refreshFailure = ServerAuthError.unauthorized
        world.bootstrap.failures = [ServerAuthError.unauthorized, ServerAuthError.unauthorized]
        await world.coordinator.submitPIN(AnnouncementWorld.pin)
        await world.coordinator.submitPIN(AnnouncementWorld.pin)
        await world.coordinator.waitForSessionCheck()

        #expect(world.coordinator.state == .signInRequired)
        #expect(world.announcer.messages == [RootCoordinator.sessionEndedMessage])
    }

    @Test(.timeLimit(.minutes(1))) func signingInAsAnotherAccountThanTheRowTappedAnnouncesTheNotice() async {
        let world = AnnouncementWorld()
        defer { world.tearDown() }

        await world.coordinator.signIn(expecting: RememberedAccountSummary(accountID: "user_other", workspaceID: AnnouncementWorld.workspaceID, createdAtMilliseconds: 1))

        let notice = world.coordinator.accountMismatchNotice
        #expect(notice != nil)
        #expect(world.announcer.messages == [notice].compactMap { $0 })
    }

    @Test(.timeLimit(.minutes(1))) func aPlainSignInAnnouncesNothing() async {
        let world = AnnouncementWorld()
        defer { world.tearDown() }
        await world.coordinator.signIn()
        #expect(world.announcer.messages.isEmpty)
    }

    // MARK: Never what was typed

    /// Every wrong PIN, malformed PIN, wrong code and mismatched new PIN, through to a lockout: nothing spoken carries
    /// what was typed, or any run of digits that could be one.
    @Test(.timeLimit(.minutes(1))) func nothingAnnouncedEverContainsTheTypedDigits() async throws {
        let world = await AnnouncementWorld.lockedGate()
        defer { world.tearDown() }
        var typed: [String] = []
        for pin in ["999999", "123450", "12345", "765432", "111111", "222222"] {
            typed.append(pin)
            await world.coordinator.submitUnlockPIN(pin)
        }
        world.coordinator.startPINRecovery()
        let flow = try #require(world.coordinator.pinRecovery)
        await flow.sendCode()
        for code in ["000000", "987654", "98765"] {
            typed.append(code)
            await flow.submitCode(code)
        }
        await flow.submitCode("123456")
        typed += ["123456", "445566", "445567", "55"]
        flow.submitNewPIN("55")
        flow.submitNewPIN("445566")
        await flow.submitConfirmPIN("445567")

        #expect(world.announcer.messages.count >= 8, "The run produced announcements to check: \(world.announcer.messages)")
        for message in world.announcer.messages {
            for input in typed { #expect(!message.contains(input), "\(message) repeats \(input)") }
            #expect(message.firstMatch(of: /\d{3,}/) == nil, "\(message) carries a run of digits")
        }
    }
}

// MARK: The UI-test log

@MainActor
struct UITestAnnouncementLogTests {
    @Test func itKeepsEveryAnnouncementInOrderAndStillPostsEachOne() {
        let live = RecordingAnnouncer()
        let log = UITestAnnouncementLog(forwardingTo: live)
        #expect(log.summary == nil, "Nothing is shown before the first announcement")

        log.announce("Incorrect PIN. Try again.")
        log.announce("Incorrect PIN. Try again.")

        #expect(log.messages == ["Incorrect PIN. Try again.", "Incorrect PIN. Try again."])
        #expect(log.summary == "2: Incorrect PIN. Try again.", "The count tells two equal announcements apart")
        #expect(live.messages == log.messages)
    }
}

// MARK: Test doubles

/// Keeps every announcement in order, in place of VoiceOver.
@MainActor final class RecordingAnnouncer: Announcer {
    private(set) var messages: [String] = []
    func announce(_ message: String) { messages.append(message) }
    func reset() { messages.removeAll() }
}

private func isHome(_ state: RootCoordinator.State) -> Bool {
    if case .home = state { return true }
    return false
}

/// One account over the real local setup service in a temporary folder, with fake WorkOS, server and Forgot PIN.
@MainActor private final class AnnouncementWorld {
    nonisolated static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let pin = "004286"

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa59-\(UUID().uuidString)", isDirectory: true)
    let announcer = RecordingAnnouncer()
    let auth = AnnounceAuth()
    let sessions = AnnounceSessions()
    let bootstrap = AnnounceBootstrap()
    let recovery = AnnounceRecoveryClient()
    let clock = AnnounceClock()
    let credentials = UnlockTestCredentials()
    private(set) var coordinator: RootCoordinator!

    init() { coordinator = makeCoordinator() }

    /// Signed in, PIN created, then locked by a return from the background (auto-lock defaults to immediately), with
    /// nothing announced on the way.
    static func lockedGate() async -> AnnouncementWorld {
        let world = AnnouncementWorld()
        await world.coordinator.signIn()
        await world.coordinator.submitPIN(pin)
        await world.coordinator.submitPIN(pin)
        #expect(isHome(world.coordinator.state))
        world.coordinator.didEnterBackground()
        world.coordinator.willEnterForeground()
        #expect(world.coordinator.state == .locked(workspaceID: workspaceID, feedback: nil))
        #expect(world.announcer.messages.isEmpty, "Setting up and locking announce nothing: \(world.announcer.messages)")
        return world
    }

    /// A new process over the same disk, Keychain and session, announcing to the same recorder.
    func relaunch() -> RootCoordinator {
        coordinator = makeCoordinator()
        return coordinator
    }

    func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func makeCoordinator() -> RootCoordinator {
        let installations = AnnounceInstallation()
        let session = AuthSession(auth: auth, sessions: sessions, installations: installations, bootstrap: bootstrap)
        let clock = clock
        let setup = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { Self.workspaceID })
        return RootCoordinator(
            authSession: session,
            setup: setup,
            modules: AnnounceModules(),
            pinRecoveryServices: PINRecoveryServices(client: recovery, installations: installations),
            sessionMonitor: SessionMonitor(authSession: session, now: { clock.now }),
            announcer: announcer,
            now: { clock.now }
        )
    }
}

@MainActor private final class AnnounceClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

@MainActor private final class AnnounceAuth: AuthProvider {
    var refreshFailure: Error?
    func signIn() async throws -> AuthTokens { AuthTokens(accessToken: "access", refreshToken: "refresh") }
    func refresh(_ token: String) async throws -> AuthTokens {
        if let refreshFailure { throw refreshFailure }
        return AuthTokens(accessToken: "new-access", refreshToken: "new-refresh")
    }
}

@MainActor private final class AnnounceSessions: SessionStore {
    var tokens: AuthTokens?
    var accountID: String?
    func save(_ tokens: AuthTokens) async throws { self.tokens = tokens }
    func load() async throws -> AuthTokens? { tokens }
    func saveAccountID(_ accountID: String?) async throws { self.accountID = accountID }
    func loadAccountID() async throws -> String? { accountID }
    func clear() async throws {
        tokens = nil
        accountID = nil
    }
}

@MainActor private final class AnnounceInstallation: InstallationStore {
    func installationID() async throws -> String { "01ARZ3NDEKTSV4RRFFQ69G5FAV" }
}

/// Confirms `user_one` unless `failures` has an error queued for this request.
@MainActor private final class AnnounceBootstrap: BootstrapClient {
    var failures: [Error] = []
    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity {
        if !failures.isEmpty { throw failures.removeFirst() }
        return BootstrapIdentity(accountID: "user_one", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", email: "one@example.com")
    }
}

/// Forgot PIN without a server: 123456 verifies, any other code is incorrect, and queued errors come first.
@MainActor private final class AnnounceRecoveryClient: PINRecoveryClient {
    var startErrors: [PINRecoveryError] = []
    var verifyErrors: [PINRecoveryError] = []

    func start(installationID: String) async throws -> PINRecoveryChallenge {
        if !startErrors.isEmpty { throw startErrors.removeFirst() }
        return PINRecoveryChallenge(challengeID: "01ARZ3NDEKTSV4RRFFQ69G5FAW", expiresAt: Date(timeIntervalSince1970: 1_800_000_600))
    }

    func verify(installationID: String, challengeID: String, code: String) async throws {
        if !verifyErrors.isEmpty { throw verifyErrors.removeFirst() }
        guard code == "123456" else { throw PINRecoveryError.invalidCode }
    }
}

@MainActor private final class AnnounceModules: ModuleStartHook {
    func startModules(accountID: String, workspaceID: String) async {}
    func stopModules() async {}
    func accountSignedOut(workspaceID: String, erased: Bool) async {}
    func cleanUpExternalData(accountID: String, workspaceID: String) async {}
}
