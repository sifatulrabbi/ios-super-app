import Foundation
import ModuleHost
import Observation

/// Runs after the workspace opens behind the PIN gate. Module startup plugs in here and must not run anywhere else.
/// It begins startup and returns without waiting for modules, so Home never waits on one.
@MainActor protocol ModuleStartHook {
    func startModules(accountID: String, workspaceID: String) async
    /// Stops every module of the open workspace when the shell leaves it: signing out, a failed unlock, Try again, or
    /// another sign-in. An auto-lock never calls it: the modules keep running behind the PIN gate.
    func stopModules() async
    /// The shell left the account's workspace (its modules already stopped): its iOS alerts go, and when its data was
    /// erased, its diagnostic log entries too.
    func accountSignedOut(workspaceID: String, erased: Bool) async
    /// The account is about to be erased (its session gone, its modules stopped, its folder still there): every module
    /// removes what it keeps outside that folder. Best effort; it never fails the erase, and logs what didn't finish.
    func cleanUpExternalData(accountID: String, workspaceID: String) async
}

@MainActor struct NoModuleStartHook: ModuleStartHook {
    func startModules(accountID: String, workspaceID: String) async {}
    func stopModules() async {}
    func accountSignedOut(workspaceID: String, erased: Bool) async {}
    func cleanUpExternalData(accountID: String, workspaceID: String) async {}
}

@MainActor @Observable final class RootCoordinator {
    enum PINPhase: Equatable { case create, confirm }

    enum UnlockFeedback: Equatable {
        case invalidFormat
        case wrongPIN
        case lockedOut(retryAfterSeconds: Int)
    }

    enum State: Equatable {
        case signedOut
        case authenticating
        case bootstrapping
        case pinCreation(workspaceID: String, phase: PINPhase, message: String?)
        case savingPIN
        case locked(workspaceID: String, feedback: UnlockFeedback?)
        case unlocking(workspaceID: String)
        case startingWorkspace(workspaceID: String)
        case home(workspaceID: String)
        case signingOut
        case localSetupError
        case recoverableError
        case signInRequired
        case serverRejected
    }

    /// Every change goes through `leaveRunningWorkspaceIfNeeded`, so no route out of the workspace (sign-out, a failed
    /// unlock, Try again, a sign-in) can leave its modules running under another screen or account.
    private(set) var state: State = .signedOut {
        didSet {
            leaveRunningWorkspaceIfNeeded()
            dropPINRecoveryIfGateLeft()
            // Every route to Home passes here, so reaching it (a first open, an unlock) is when the session is checked.
            if case .home = state, oldValue != state { checkSessionIfDue() }
            if let message = Self.announcement(from: oldValue, to: state) { announcer.announce(message) }
        }
    }

    /// What VoiceOver hears as `state` becomes `new` (ISA-59): the gate's and PIN creation's message, on every
    /// assignment that shows one, since each follows a submit (two wrong PINs in a row are two announcements). The one
    /// exception is a lockout replacing a lockout: that is the gate re-reading it (its countdown), not news.
    static func announcement(from old: State, to new: State) -> String? {
        switch new {
        case let .locked(_, feedback?):
            if feedback.isLockedOut, case .locked(_, let previous?) = old, previous.isLockedOut { return nil }
            return feedback.message
        case let .pinCreation(_, _, message?):
            return message
        default:
            return nil
        }
    }

    /// What went wrong when the state is `.localSetupError`, for the recovery screen.
    struct SetupFailure: Equatable {
        /// nil when the failure wasn't one of the setup service's own errors.
        var error: LocalSetupError?
        var code: String { error?.code ?? "local_setup_error" }
        /// Set when the failure happened opening this workspace's shell database.
        var workspaceID: String?
        /// A last-good copy exists and restoring it is safe for this failure.
        var canRestore: Bool
        /// The last restore attempt failed; its code.
        var restoreFailedCode: String?
    }

    private(set) var setupFailure: SetupFailure?
    private let authSession: AuthSession
    private let setup: any LocalSetupServicing
    private let modules: any ModuleStartHook
    private let presentations: any PresentationDismissing
    private let announcer: any Announcer
    /// Every operation takes one; after each await it checks `isCurrent` before changing anything.
    private let generations = Generations()
    private var activeAccountID: String?
    /// The open account's email, for Settings' label only. Set and cleared with `activeAccountID`.
    private var activeAccountEmail: String?
    private var firstPIN: String?
    /// The open account's auto-lock choice, read when its workspace opens.
    private(set) var autoLock = AutoLock.defaultValue
    /// When the app last went to the background from Home; nil otherwise.
    private var backgroundedAt: Date?
    private let now: () -> Date

    /// `pinRecoveryServices` enables Forgot PIN on the gate; nil leaves it off.
    /// `sessionMonitor` must wrap this same `authSession`, so its refresh is shared with sign-in's; nil checks nothing.
    /// `log` records what the shell itself decided (an ended session, a Forgot PIN save that failed); nil records nothing.
    /// `announcer` speaks the gate's errors and the notices to VoiceOver as they appear; nil announces nothing.
    init(authSession: AuthSession, setup: any LocalSetupServicing, modules: (any ModuleStartHook)? = nil, presentations: (any PresentationDismissing)? = nil, pinRecoveryServices: PINRecoveryServices? = nil, sessionMonitor: SessionMonitor? = nil, log: DiagnosticLog? = nil, announcer: (any Announcer)? = nil, now: @escaping () -> Date = Date.init) {
        self.announcer = announcer ?? NoAnnouncer()
        self.pinRecoveryServices = pinRecoveryServices
        self.now = now
        self.presentations = presentations ?? NoPresentationDismissal()
        self.authSession = authSession
        self.setup = setup
        self.modules = modules ?? NoModuleStartHook()
        self.sessionMonitor = sessionMonitor
        self.log = log
    }

    func signIn() async {
        // Not mid-erase: WorkOS may sign in as the account being erased, and that isn't known until afterwards.
        guard erasingAccountID == nil else { return }
        // A plain sign-in expects no particular account, so no earlier notice carries over.
        accountMismatchNotice = nil
        await performSignIn(expecting: nil)
    }

    /// `gateOnCancel`, when set, is the PIN gate a cancelled sign-in returns to instead of the signed-out picker.
    private func performSignIn(expecting expected: String?, gateOnCancel: (accountID: String, workspaceID: String)? = nil) async {
        sessionEndedNotice = nil
        let operation = generations.next()
        // Bound to this sign-in, so one that was cancelled, failed, or superseded never judges a later one.
        expectedAccount = expected.map { (operation, $0) }
        firstPIN = nil
        // Leaves any running workspace (see `state`); its stop finishes before another account can open.
        state = .authenticating
        await leaving?.value
        guard operation.isCurrent else { return }
        let outcome = await authSession.signIn(isCurrent: { operation.isCurrent }, willBootstrap: { state = .bootstrapping })
        // Assumes `.cancelled` comes only from the person closing the WorkOS sheet, before anything is saved: the
        // session and its account binding are as they were, so the gate's account can still unlock there.
        if case .cancelled = outcome, let gate = gateOnCancel {
            if operation.isCurrent {
                expectedAccount = nil
                await showGate(accountID: gate.accountID, workspaceID: gate.workspaceID, operation: operation)
            }
            return
        }
        // Any other failure of a `gateOnCancel` sign-in lands on a signed-out or error screen with the gate's
        // `activeAccountID` and `activeAccountEmail` still set. Harmless: the next confirmed sign-in overwrites both, and
        // every reader that acts on them (signOut, unlock, Forgot PIN, the session check) needs `.home` or `.locked`.
        await apply(outcome, operation: operation, cancelled: .signedOut)
    }

    // MARK: Auto-lock

    /// The app went to the background. Time away counts from Home and from the steps that lead there after the PIN
    /// (unlocking, opening the workspace), since those can reach Home while the app is away. The first background since
    /// the last return is the one that counts.
    func didEnterBackground() {
        switch state {
        case .home, .unlocking, .startingWorkspace:
            if backgroundedAt == nil { backgroundedAt = now() }
        default:
            break
        }
    }

    /// The app is back. Decided at once, with no waiting: if it was away at least the account's auto-lock time, the PIN
    /// gate replaces whatever was showing in this same update, so no screen is usable past the limit and a notification
    /// tap that woke the app waits for the PIN. The app switcher shows a blank cover instead of the last screen
    /// (`AppSwitcherCover`, ISA-91), which comes off as the scene is active again. A lock only hides the workspace: its
    /// modules keep running (V1 spec), and the next unlock goes back to Home on them. An unfinished unlock or workspace
    /// start is cancelled; if it had already asked the modules to start, they keep starting, and the next unlock finds
    /// them as if from Home; otherwise the next unlock opens and starts the workspace in full.
    func willEnterForeground() {
        // Runs after the lock decision below: a return that locks checks nothing until the unlock reaches Home again.
        defer { if case .home = state { checkSessionIfDue() } }
        let since = backgroundedAt
        backgroundedAt = nil
        guard let since, let limit = autoLock.seconds, now().timeIntervalSince(since) >= limit else { return }
        let workspaceID: String
        switch state {
        case let .home(id), let .unlocking(id), let .startingWorkspace(id): workspaceID = id
        default: return
        }
        _ = generations.next()
        state = .locked(workspaceID: workspaceID, feedback: nil)
        // Taking the shell off screen doesn't close what it presented; an alert stayed over the gate, still tappable.
        presentations.dismissAll()
    }

    /// One start of a workspace's modules in this process. `start` tells two runs of the same workspace apart (signed
    /// out, then in again), so state kept for a run, like the shell's navigation, never outlives it.
    struct RunningWorkspace: Equatable {
        let accountID: String
        let workspaceID: String
        let start: Int
    }

    /// The workspace whose modules this process asked to start, set just before asking. A lock leaves them running, so
    /// an unlock finding this set (for the same account) returns straight to Home. Any state outside that workspace's
    /// gate, unlock, start, and Home stops them and clears it.
    private(set) var runningWorkspace: RunningWorkspace?
    private var workspaceStarts = 0
    /// The stop (and alert removal) of the workspace last left. Everything that starts, erases, or signs in awaits it.
    private var leaving: Task<Void, Never>?

    /// Waits for the last leave's stop to finish, for tests whose next step doesn't await it itself.
    func waitUntilLeft() async { await leaving?.value }

    private func leaveRunningWorkspaceIfNeeded() {
        guard let running = runningWorkspace else { return }
        switch state {
        case let .home(id), let .locked(id, _), let .unlocking(id), let .startingWorkspace(id):
            if id == running.workspaceID { return }
        default:
            break
        }
        leaveRunningWorkspace()
    }

    private func leaveRunningWorkspace() {
        guard let running = runningWorkspace else { return }
        runningWorkspace = nil
        let previous = leaving
        // Modules first, then the account's iOS alerts, as signing out keeping data does.
        leaving = Task { [modules] in
            await previous?.value
            await modules.stopModules()
            await modules.accountSignedOut(workspaceID: running.workspaceID, erased: false)
        }
    }

    /// True from going to the background until the return has been decided. Home holds notification routes meanwhile,
    /// so a tap that wakes the app can't be taken before a lock replaces Home (ISA-30 delta review).
    var awaitingReturnDecision: Bool { backgroundedAt != nil }

    /// Saves the open account's choice. The current value stays if it can't be saved.
    func setAutoLock(_ value: AutoLock) async throws {
        guard case let .home(workspaceID) = state, let accountID = activeAccountID else { return }
        try await setup.setAutoLock(value, accountID: accountID, workspaceID: workspaceID)
        autoLock = value
    }

    /// A setup failure outside opening a workspace: nothing to restore, but the screen still shows what failed.
    private func failSetup(_ error: Error?) {
        setupFailure = SetupFailure(error: error as? LocalSetupError, workspaceID: nil, canRestore: false)
        state = .localSetupError
    }

    /// Puts back the last-good shell database after the user chose to on the recovery screen, then starts over, so the
    /// PIN gate comes back before anything opens. Safe because this failure happened opening the workspace, before the
    /// module host started, so nothing has the database open. The damaged copy is moved aside, never deleted.
    /// Returns whether the backup was put back.
    @discardableResult
    func restoreShellBackup() async -> Bool {
        guard case .localSetupError = state, var failure = setupFailure, failure.canRestore, let workspaceID = failure.workspaceID, let accountID = activeAccountID else { return false }
        // Its own operation: a Try again started meanwhile wins, and a late result never overwrites its outcome.
        let operation = generations.next()
        do {
            try await setup.restoreShellBackup(accountID: accountID, workspaceID: workspaceID)
        } catch {
            guard operation.isCurrent else { return false }
            failure.restoreFailedCode = (error as? LocalSetupError)?.code ?? "restore_failed"
            setupFailure = failure
            return false
        }
        guard operation.isCurrent else { return true }
        setupFailure = nil
        await restore()
        return true
    }

    /// The account whose workspace failed, so a diagnostic export can include its shell section.
    var failedAccount: (accountID: String, workspaceID: String)? {
        guard let workspaceID = setupFailure?.workspaceID, let accountID = activeAccountID else { return nil }
        return (accountID, workspaceID)
    }

    // MARK: Signing out and remembered accounts

    /// The accounts set up on this iPhone, for the signed-out screen's picker.
    private(set) var rememberedAccounts: [RememberedAccountSummary] = []

    /// How Settings names the signed-in account: the same label as the picker.
    var signedInLabel: String { activeAccountID.map { AccountDisplay.label(accountID: $0, email: activeAccountEmail) } ?? "this account" }

    func loadRememberedAccounts() async {
        rememberedAccounts = (try? await setup.rememberedAccounts()) ?? []
    }

    /// Signs out of the open (or locked) account. Its modules stop first (they run behind the gate too, so this covers a
    /// sign-out from a lock screen) and its iOS alerts go; then, when `eraseData`,
    /// only that account's local data is removed; then the session is forgotten, after a best-effort server logout of at
    /// most a few seconds (ISA-44) whose result changes nothing. Keeping the data keeps the workspace,
    /// PIN, and lockout, so signing in again as the same user asks for the existing PIN.
    func signOut(eraseData: Bool) async {
        await signOut(eraseData: eraseData, sessionEnded: false)
    }

    /// `sessionEnded`: the session check found the session over (ISA-42), so this keep-data sign-out lands on the
    /// sign-in screen with a notice instead of the picker.
    private func signOut(eraseData: Bool, sessionEnded: Bool) async {
        let workspaceID: String
        switch state {
        case let .home(id): workspaceID = id
        // The gate offers only keep-data sign-out. Erasing needs Home, so an erase confirmed in an alert that outlived
        // a lock does nothing.
        case let .locked(id, _) where !eraseData: workspaceID = id
        default: return
        }
        guard let accountID = activeAccountID else { return }
        _ = generations.next()
        let wasRunning = runningWorkspace != nil
        // ISA-44: a sign-out the person chose also asks the server to end the session, while the tokens are still saved.
        // Best effort, alongside the modules' stop, and bounded by AuthSession's timeout, so it never holds up or changes
        // the sign-out. Not for an ended session (ISA-42): there is nothing left to end, and trying would spend a refresh.
        let serverLogout: Task<Void, Never>? = sessionEnded ? nil : Task { [authSession] in await authSession.endServerSession() }
        // Leaving the workspace stops its modules, then removes its alerts.
        state = .signingOut
        // Nobody asked for this one, so whatever was open over Home (an erase alert, a module's alert, the diagnostics
        // share sheet) closes in this same update, as on a lock; it must not stay over "Sign in again".
        if sessionEnded { presentations.dismissAll() }
        await leaving?.value
        // Alerts go first: harmless if the app dies here, and none is left for a signed-out account. From a cold-launch
        // gate nothing ran, but alerts from an earlier process may still be waiting.
        if !wasRunning { await modules.accountSignedOut(workspaceID: workspaceID, erased: false) }
        // The session goes before any data does: a crash mid-erase must leave the user signed out, never signed in on a
        // session they asked to end with the account half gone. A session that can't be cleared stops the erase for the
        // same reason. A crash right here keeps the data and the account in the picker. So does a kill during the wait for
        // the server logout just below (up to its few-second timeout): the tokens are still saved, so the next launch opens
        // the PIN gate as if no sign-out was asked for, and if the server did revoke the session, ISA-42's check on the
        // next Home finds it ended and signs out then.
        await serverLogout?.value
        do {
            try await authSession.clear()
        } catch {
            failSetup(error)
            return
        }
        activeAccountID = nil
        activeAccountEmail = nil
        expectedAccount = nil
        accountMismatchNotice = nil
        if eraseData {
            // Modules' external data goes before the folder (ISA-33): a crash before the folder's rename leaves the account
            // in the picker, and erasing it again runs the cleanups again. After the rename, the next launch finishes the
            // erase without knowing the modules, so anything left outside the folder would stay forever.
            await modules.cleanUpExternalData(accountID: accountID, workspaceID: workspaceID)
            do {
                try await setup.eraseAccount(accountID: accountID, workspaceID: workspaceID)
            } catch {
                // An erase that stopped after its rename is finished on the next launch.
                failSetup(error)
                return
            }
            // The log entries only once the account really is gone.
            await modules.accountSignedOut(workspaceID: workspaceID, erased: true)
        }
        firstPIN = nil
        backgroundedAt = nil
        autoLock = .defaultValue
        setupFailure = nil
        await loadRememberedAccounts()
        sessionEndedNotice = sessionEnded ? Self.sessionEndedMessage : nil
        state = sessionEnded ? .signInRequired : .signedOut
        // Nobody asked for this sign-in screen, so VoiceOver says why it appeared.
        if sessionEnded { announcer.announce(Self.sessionEndedMessage) }
    }

    // MARK: Session check (ISA-42)

    /// Shown on the sign-in screen after the session check signed the account out; cleared by the next sign-in.
    private(set) var sessionEndedNotice: String?
    static let sessionEndedMessage = "Your session ended. Sign in again."
    private let sessionMonitor: SessionMonitor?
    private let log: DiagnosticLog?
    /// The last check this coordinator started, so tests can wait for it.
    private var sessionCheck: Task<Void, Never>?

    /// Waits for the last session check (and what it led to, including a check it started again) to finish, for tests.
    func waitForSessionCheck() async {
        while let check = sessionCheck {
            await check.value
            if sessionCheck == check { return }
        }
    }

    /// Asks the monitor for a check of the open account's session; it decides whether one is due. Only from Home: never
    /// behind the gate, while unlocking, or while the workspace opens. A result that arrives once Home was left (a lock,
    /// a sign-out, another account) is dropped, even if Home came back meanwhile; then this asks again, since a Home that
    /// came back while the check was out found one in flight and started none. Not a loop: it acts only on Home, and
    /// only when a check is due.
    private func checkSessionIfDue() {
        guard let sessionMonitor, case let .home(workspaceID) = state, let accountID = activeAccountID else { return }
        // The current operation, not a new one: a check must never cancel what the person is doing.
        let operation = generations.current
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            operation.isCurrent && self?.state == .home(workspaceID: workspaceID) && self?.activeAccountID == accountID
        }
        guard let check = sessionMonitor.checkIfDue(accountID: accountID, isCurrent: isCurrent) else { return }
        sessionCheck = Task { [weak self] in
            let result = await check.value
            guard isCurrent() else {
                self?.checkSessionIfDue()
                return
            }
            await self?.apply(result, accountID: accountID, workspaceID: workspaceID, isCurrent: isCurrent)
        }
    }

    private func apply(_ result: SessionMonitor.Result, accountID: String, workspaceID: String, isCurrent: @MainActor () -> Bool) async {
        switch result {
        case .unchanged:
            // Offline or a server problem: the workspace stays usable and nothing is shown or logged (V1 spec story 14).
            return
        case let .confirmed(identity):
            // Backfills the email for an account restored from a saved session (ISA-38). Only a label: never logged.
            // Re-checked right before the write; `saveEmail` also never creates a row, so an erased account can't come back.
            guard let email = identity.email, email != activeAccountEmail, isCurrent() else { return }
            try? await setup.saveEmail(accountID: accountID, email: email)
            if isCurrent() { activeAccountEmail = email }
        case let .ended(reason):
            // Confirmed online: back to sign-in, keeping the workspace, PIN, and data (V1 spec story 15). Logged after the
            // sign-out, so no await sits between the check above and it, and only when it really signed out (a session
            // that can't be cleared shows the setup error instead); only the typed reason and the workspace go in.
            await signOut(eraseData: false, sessionEnded: true)
            guard state == .signInRequired else { return }
            await log?.record(.warning, .session, DiagnosticLog.Code(reason), workspaceID: workspaceID)
        }
    }

    /// The account the picker's X is erasing, while it runs. The modules' cleanups can take a while with the screen still
    /// signed out, so meanwhile a second erase and every sign-in are ignored, and the picker disables those buttons.
    /// The erase waits at most the host's startup limit for the cleanups, so this is short.
    private(set) var erasingAccountID: String?

    /// The picker's X: removes one remembered account's local data, after the user confirmed it by name. Only while
    /// signed out, so no workspace is open.
    func eraseRememberedAccount(_ account: RememberedAccountSummary) async throws {
        guard case .signedOut = state, erasingAccountID == nil else { return }
        erasingAccountID = account.accountID
        defer { erasingAccountID = nil }
        // Signed out means the funnel already left any running workspace; its stop must finish before files go.
        await leaving?.value
        guard case .signedOut = state else { return }
        // A session left bound to this account (sign-in finished, setup didn't) goes first, as in signOut, and one that
        // can't be cleared stops the erase.
        if (try? await authSession.savedAccountID()) == account.accountID { try await authSession.clear() }
        // Before the folder goes, as in signOut.
        await modules.cleanUpExternalData(accountID: account.accountID, workspaceID: account.workspaceID)
        try await setup.eraseAccount(accountID: account.accountID, workspaceID: account.workspaceID)
        await modules.accountSignedOut(workspaceID: account.workspaceID, erased: true)
        await loadRememberedAccounts()
    }

    /// Set when a picker row was tapped, for that sign-in only: it may turn out to be a different WorkOS user.
    private var expectedAccount: (operation: Generation, accountID: String)?
    /// Shown on the next screen when the person signed in as an account other than the row they tapped.
    private(set) var accountMismatchNotice: String?

    /// Signs in from a picker row. WorkOS decides who signs in; this only notices when it isn't the account tapped.
    func signIn(expecting account: RememberedAccountSummary) async {
        // Any row, as in signIn(): WorkOS decides who signs in, so it could be the account being erased.
        guard erasingAccountID == nil else { return }
        accountMismatchNotice = nil
        await performSignIn(expecting: account.accountID)
    }

    /// Cold launch: a saved session plus a remembered ready account goes straight to the PIN gate with no network call.
    func restore() async {
        let operation = generations.next()
        firstPIN = nil
        do {
            // Only the account the server confirmed for this session may open its gate, so another user's session cannot reach it.
            if try await authSession.hasSavedSession(), let accountID = try await authSession.savedAccountID(),
               let remembered = try await setup.rememberedAccount(accountID: accountID) {
                guard operation.isCurrent else { return }
                activeAccountID = remembered.accountID
                activeAccountEmail = remembered.email
                await showGate(accountID: remembered.accountID, workspaceID: remembered.workspaceID, operation: operation)
                return
            }
        } catch {
            if operation.isCurrent { failSetup(error) }
            return
        }
        guard operation.isCurrent else { return }
        await retryBootstrap()
    }

    /// Re-reads the persisted lockout so the gate reopens once it has run out.
    func refreshLockout() async {
        guard case let .locked(workspaceID, .lockedOut) = state, let accountID = activeAccountID else { return }
        await showGate(accountID: accountID, workspaceID: workspaceID, operation: generations.current)
    }

    /// Sleeps through a lockout and re-checks until the gate reopens. A re-check may report the same time left, so this
    /// loops on the state instead of relying on the state changing. Re-checks at least once a minute so a long lockout's
    /// message counts down. Stops if the sleep throws (the view went away).
    func waitOutLockout(sleep: (Int) async throws -> Void) async {
        while case let .locked(_, .lockedOut(seconds)) = state {
            do { try await sleep(min(seconds, 60)) } catch { return }
            await refreshLockout()
        }
    }

    func submitUnlockPIN(_ pin: String) async {
        guard case let .locked(workspaceID, feedback) = state else { return }
        if case .lockedOut = feedback { return }
        guard PINInput.isValid(pin) else {
            state = .locked(workspaceID: workspaceID, feedback: .invalidFormat)
            return
        }
        guard let accountID = activeAccountID else { failSetup(nil); return }
        let operation = generations.next()
        state = .unlocking(workspaceID: workspaceID)
        do {
            let result = try await setup.unlock(accountID: accountID, workspaceID: workspaceID, pin: pin)
            guard operation.isCurrent else { return }
            switch result {
            case .unlocked:
                await startWorkspace(accountID: accountID, workspaceID: workspaceID, operation: operation)
            case .wrongPIN:
                state = .locked(workspaceID: workspaceID, feedback: .wrongPIN)
            case .lockedOut(let milliseconds):
                state = .locked(workspaceID: workspaceID, feedback: .lockedOut(retryAfterSeconds: Self.seconds(milliseconds)))
            }
        } catch {
            if operation.isCurrent { failSetup(error) }
        }
    }

    func retryBootstrap() async {
        let operation = generations.next()
        firstPIN = nil
        let outcome = await authSession.confirmSavedSession(isCurrent: { operation.isCurrent }, willBootstrap: { state = .bootstrapping })
        await apply(outcome, operation: operation, cancelled: .recoverableError)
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
            // Back to Create, as Forgot PIN does: the mistake may have been in either entry, and keeping the first PIN
            // would make it the only one that can ever be confirmed (ISA-88).
            firstPIN = nil
            state = .pinCreation(workspaceID: workspaceID, phase: .create, message: "PINs did not match. Create your PIN again.")
            return
        }
        guard let accountID = activeAccountID else { failSetup(nil); return }
        let operation = generations.next()
        state = .savingPIN
        defer { firstPIN = nil }
        do {
            try await setup.createPIN(accountID: accountID, workspaceID: workspaceID, pin: pin)
        } catch {
            guard operation.isCurrent else { return }
            if let setupError = error as? LocalSetupError, setupError == .credentialAlreadyExists {
                // Let prepare() mark the account ready before showing the gate. The account is already confirmed, so no network call is needed.
                await prepareLocalAccount(accountID, operation: operation)
            } else {
                failSetup(error)
            }
            return
        }
        guard operation.isCurrent else { return }
        await startWorkspace(accountID: accountID, workspaceID: workspaceID, operation: operation)
    }

    /// The only path to Home: open the shell database, then run the module-start hook. After an auto-lock the workspace
    /// is still running, so Home comes straight back: the shell database is never reopened (or migrated) under running
    /// modules, and they aren't started twice.
    private func startWorkspace(accountID: String, workspaceID: String, operation: Generation) async {
        if let running = runningWorkspace {
            // Every route here comes from this workspace's gate or PIN creation, and any other state on the way left
            // other workspaces (see `state`), so a running one is this one. Were it ever another, starting this one
            // on top of it is worse than not starting.
            guard running.accountID == accountID, running.workspaceID == workspaceID else { return }
            accountMismatchNotice = nil
            state = .home(workspaceID: workspaceID)
            return
        }
        state = .startingWorkspace(workspaceID: workspaceID)
        await leaving?.value
        guard operation.isCurrent else { return }
        do {
            try await openWorkspace(accountID: accountID, workspaceID: workspaceID).value
        } catch {
            guard operation.isCurrent else { return }
            let setupError = error as? LocalSetupError
            // Only where the last-good copy is the fix (a failed migration, a corrupt database). Elsewhere the live database is
            // fine or newer, and a restore would silently discard everything since the backup (ISA-29 data-safety review).
            let restorable = setupError?.restoreHelps == true
            let hasBackup = restorable ? await setup.hasShellBackup(accountID: accountID, workspaceID: workspaceID) : false
            guard operation.isCurrent else { return }
            setupFailure = SetupFailure(error: setupError, workspaceID: workspaceID, canRestore: hasBackup)
            state = .localSetupError
            return
        }
        guard operation.isCurrent else { return }
        // A choice that can't be read keeps the default rather than keeping the user out.
        let chosen = (try? await setup.autoLock(accountID: accountID, workspaceID: workspaceID)) ?? .defaultValue
        guard operation.isCurrent else { return }
        autoLock = chosen
        // Before the await: a lock during the start cancels this operation but not the start itself.
        workspaceStarts += 1
        runningWorkspace = RunningWorkspace(accountID: accountID, workspaceID: workspaceID, start: workspaceStarts)
        await modules.startModules(accountID: accountID, workspaceID: workspaceID)
        if operation.isCurrent {
            accountMismatchNotice = nil
            state = .home(workspaceID: workspaceID)
        }
    }

    /// The open in flight, if any. A lock cancels the start that asked for it but not the open itself, so the next unlock
    /// joins it instead of opening (and maybe migrating) the same database a second time at once.
    private var opening: (accountID: String, workspaceID: String, task: Task<Void, Error>)?

    private func openWorkspace(accountID: String, workspaceID: String) -> Task<Void, Error> {
        if let opening, opening.accountID == accountID, opening.workspaceID == workspaceID { return opening.task }
        let task = Task { [setup, weak self] in
            defer { self?.finishOpening(workspaceID: workspaceID) }
            try await setup.openWorkspace(accountID: accountID, workspaceID: workspaceID)
        }
        opening = (accountID, workspaceID, task)
        return task
    }

    private func finishOpening(workspaceID: String) {
        if opening?.workspaceID == workspaceID { opening = nil }
    }

    /// Shows the PIN gate, already closed if a persisted lockout is still running.
    private func showGate(accountID: String, workspaceID: String, operation: Generation) async {
        // The lockout read only shapes the message; unlock() re-checks it, so a failed read can safely show an open gate.
        let remaining = try? await setup.lockoutRemaining(accountID: accountID, workspaceID: workspaceID)
        guard operation.isCurrent else { return }
        state = .locked(workspaceID: workspaceID, feedback: remaining.flatMap { $0 }.map { .lockedOut(retryAfterSeconds: Self.seconds($0)) })
    }

    private static func seconds(_ milliseconds: Int64) -> Int {
        Int((milliseconds + 999) / 1_000)
    }

    /// Applies how confirming the session ended. `cancelled` is the state a cancelled step leads to: signed out for a
    /// sign-in the person backed out of, the retry screen otherwise.
    private func apply(_ outcome: AuthSession.Outcome, operation: Generation, cancelled: State) async {
        switch outcome {
        case .superseded:
            return
        case let .confirmed(identity):
            // The operation can be superseded while the binding is saved; a superseded one must not name the open account.
            guard operation.isCurrent else { return }
            // This bootstrap just confirmed the session (a sign-in, a cold launch): it counts as the account's check, so
            // the Home it leads to doesn't bootstrap a second time (ISA-42).
            sessionMonitor?.recordConfirmation(accountID: identity.accountID)
            await openConfirmedAccount(identity, operation: operation)
        case .noSession:
            if operation.isCurrent { state = .signedOut }
        case .cancelled:
            if operation.isCurrent { state = cancelled }
        // A refused bootstrap (a 4xx other than 401) asks for a new sign-in here, as it did before the session check split it out.
        case .rejected, .requestRefused:
            if operation.isCurrent { state = .signInRequired }
        case .serverRejected:
            if operation.isCurrent { state = .serverRejected }
        case .unavailable:
            if operation.isCurrent { state = .recoverableError }
        }
    }

    private func openConfirmedAccount(_ identity: BootstrapIdentity, operation: Generation) async {
        activeAccountID = identity.accountID
        activeAccountEmail = identity.email
        await prepareLocalAccount(identity.accountID, email: identity.email, operation: operation)
        // No email this time (the server's lookup failed): Settings uses the one saved earlier, as the picker does.
        if identity.email == nil, operation.isCurrent, activeAccountID == identity.accountID {
            let saved = await setup.savedEmail(accountID: identity.accountID)
            if operation.isCurrent, activeAccountID == identity.accountID { activeAccountEmail = saved }
        }
    }

    /// `email` is what this bootstrap's server answer carried; nil (no bootstrap, or none sent) keeps the saved one.
    private func prepareLocalAccount(_ accountID: String, email: String? = nil, operation: Generation) async {
        if let expected = expectedAccount {
            expectedAccount = nil
            if expected.operation == operation, expected.accountID != accountID {
                let notice = "You signed in as a different account than the one you chose, so that account opens instead."
                accountMismatchNotice = notice
                announcer.announce(notice)
            }
        }
        do {
            let result = try await setup.prepare(accountID: accountID, email: email)
            guard operation.isCurrent else { return }
            switch result {
            case .needsPIN(let workspaceID):
                state = .pinCreation(workspaceID: workspaceID, phase: .create, message: nil)
            case .existingPINRequired(let workspaceID):
                await showGate(accountID: accountID, workspaceID: workspaceID, operation: operation)
            }
        } catch {
            if operation.isCurrent { failSetup(error) }
        }
    }

    // MARK: Forgot PIN (ISA-41)

    private let pinRecoveryServices: PINRecoveryServices?
    /// Shown in place of the PIN gate while set. Lives only while that gate is up; leaving it drops the flow.
    private(set) var pinRecovery: PINRecoveryFlow?

    /// The gate's "Forgot PIN?", also during a lockout. Opens the flow on its confirm step; nothing is sent until the
    /// person chooses Send there.
    func startPINRecovery() {
        guard case let .locked(workspaceID, _) = state, let accountID = activeAccountID, let services = pinRecoveryServices else { return }
        pinRecovery?.cancel()
        pinRecovery = PINRecoveryFlow(accountID: accountID, workspaceID: workspaceID, services: services, log: log, announcer: announcer, sessionMatches: { [weak self] in
            await self?.sessionMatch(for: accountID) ?? .unknown
        }, complete: { [weak self] flow, pin in
            // With the coordinator gone nothing was saved, so the flow must not reach `.done`.
            guard let self else { throw CancellationError() }
            try await self.finishPINRecovery(flow, pin: pin)
        })
    }

    /// Back to the gate with nothing changed.
    func cancelPINRecovery() {
        pinRecovery?.cancel()
        pinRecovery = nil
    }

    /// The session ended: sign in first (V1 spec story 23). Expects the gate's account, so signing in as another one
    /// says so; the same account comes back to its PIN gate, where the person enters the PIN or chooses Forgot PIN.
    /// Closing the sign-in returns to the same gate, not the signed-out picker; the workspace was already left when
    /// sign-in began (its modules stopped, its pending iOS alerts removed, its navigation reset), as for any sign-in.
    func signInForPINRecovery() async {
        guard let flow = pinRecovery, erasingAccountID == nil else { return }
        accountMismatchNotice = nil
        await performSignIn(expecting: flow.accountID, gateOnCancel: (flow.accountID, flow.workspaceID))
    }

    /// Whom the saved session is bound to, compared with `accountID`. A read that fails, or no saved binding, is unknown.
    private func sessionMatch(for accountID: String) async -> PINRecoveryFlow.SessionMatch {
        guard let saved = try? await authSession.savedAccountID() else { return .unknown }
        return saved == accountID ? .matches : .otherAccount
    }

    /// The new PIN replaces the old one even if the gate went meanwhile: the person proved the account email and chose
    /// it. Only the current flow, with a gate still up for its account, goes on, exactly as a correct PIN does, so a
    /// workspace still running behind it comes straight back.
    private func finishPINRecovery(_ flow: PINRecoveryFlow, pin: String) async throws {
        let accountID = flow.accountID, workspaceID = flow.workspaceID
        // Defense in depth: the code was verified under this session, but a session now bound to another account, or
        // whose account can't be told, must not replace this account's PIN.
        if let refusal = await sessionMatch(for: accountID).refusal { throw refusal }
        try await setup.replacePIN(accountID: accountID, workspaceID: workspaceID, pin: pin)
        guard pinRecovery === flow, case .locked(workspaceID, _) = state, activeAccountID == accountID else { return }
        let operation = generations.next()
        state = .unlocking(workspaceID: workspaceID)
        await startWorkspace(accountID: accountID, workspaceID: workspaceID, operation: operation)
    }

    private func dropPINRecoveryIfGateLeft() {
        guard let flow = pinRecovery else { return }
        if case let .locked(id, _) = state, id == flow.workspaceID { return }
        flow.cancel()
        pinRecovery = nil
    }
}

extension RootCoordinator.UnlockFeedback {
    var isLockedOut: Bool {
        if case .lockedOut = self { return true }
        return false
    }

    /// What the gate shows, and what VoiceOver announces, for this feedback. Never includes the PIN typed.
    var message: String {
        switch self {
        case .invalidFormat: return "Enter exactly six digits."
        case .wrongPIN: return "Incorrect PIN. Try again."
        case .lockedOut(let seconds):
            if seconds < 60 { return "Too many attempts. Try again in \(seconds) \(seconds == 1 ? "second" : "seconds")." }
            let minutes = (seconds + 59) / 60
            return "Too many attempts. Try again in \(minutes) \(minutes == 1 ? "minute" : "minutes")."
        }
    }
}
