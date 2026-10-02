import Foundation
import Observation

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
        didSet { leaveRunningWorkspaceIfNeeded() }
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
    private let auth: AuthProvider
    private let sessions: SessionStore
    private let installations: InstallationStore
    private let bootstrap: BootstrapClient
    private let setup: any LocalSetupServicing
    private let modules: any ModuleStartHook
    private let presentations: any PresentationDismissing
    private var refreshTask: Task<AuthTokens, Error>?
    private var operationGeneration = 0
    private var activeAccountID: String?
    /// The open account's email, for Settings' label only. Set and cleared with `activeAccountID`.
    private var activeAccountEmail: String?
    private var firstPIN: String?
    /// The open account's auto-lock choice, read when its workspace opens.
    private(set) var autoLock = AutoLock.defaultValue
    /// When the app last went to the background from Home; nil otherwise.
    private var backgroundedAt: Date?
    private let now: () -> Date

    init(auth: AuthProvider, sessions: SessionStore, installations: InstallationStore, bootstrap: BootstrapClient, setup: any LocalSetupServicing, modules: (any ModuleStartHook)? = nil, presentations: (any PresentationDismissing)? = nil, now: @escaping () -> Date = Date.init) {
        self.now = now
        self.presentations = presentations ?? NoPresentationDismissal()
        self.auth = auth
        self.sessions = sessions
        self.installations = installations
        self.bootstrap = bootstrap
        self.setup = setup
        self.modules = modules ?? NoModuleStartHook()
    }

    func signIn() async {
        // Not mid-erase: WorkOS may sign in as the account being erased, and that isn't known until afterwards.
        guard erasingAccountID == nil else { return }
        // A plain sign-in expects no particular account, so no earlier notice carries over.
        accountMismatchNotice = nil
        await performSignIn(expecting: nil)
    }

    private func performSignIn(expecting expected: String?) async {
        let operation = nextOperation()
        // Bound to this sign-in, so one that was cancelled, failed, or superseded never judges a later one.
        expectedAccount = expected.map { (operation, $0) }
        firstPIN = nil
        // Leaves any running workspace (see `state`); its stop finishes before another account can open.
        state = .authenticating
        await leaving?.value
        guard operation == operationGeneration else { return }
        do {
            let tokens = try await auth.signIn()
            guard operation == operationGeneration else { return }
            // Clear the old binding first: the two Keychain writes are separate, and a crash between them must not pair new tokens with the old account.
            try await sessions.saveAccountID(nil)
            try await sessions.save(tokens)
            try await bootstrapSession(tokens, operation: operation)
        } catch {
            if operation == operationGeneration {
                state = error is CancellationError ? .signedOut : failureState(for: error)
            }
        }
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
    /// tap that woke the app waits for the PIN. The app-switcher snapshot and the return animation can still show the
    /// last screen until this runs; V1 has no custom privacy cover (V1 spec). A lock only hides the workspace: its
    /// modules keep running (V1 spec), and the next unlock goes back to Home on them. An unfinished unlock or workspace
    /// start is cancelled; if it had already asked the modules to start, they keep starting, and the next unlock finds
    /// them as if from Home; otherwise the next unlock opens and starts the workspace in full.
    func willEnterForeground() {
        let since = backgroundedAt
        backgroundedAt = nil
        guard let since, let limit = autoLock.seconds, now().timeIntervalSince(since) >= limit else { return }
        let workspaceID: String
        switch state {
        case let .home(id), let .unlocking(id), let .startingWorkspace(id): workspaceID = id
        default: return
        }
        _ = nextOperation()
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
        let operation = nextOperation()
        do {
            try await setup.restoreShellBackup(accountID: accountID, workspaceID: workspaceID)
        } catch {
            guard operation == operationGeneration else { return false }
            failure.restoreFailedCode = (error as? LocalSetupError)?.code ?? "restore_failed"
            setupFailure = failure
            return false
        }
        guard operation == operationGeneration else { return true }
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
    /// only that account's local data is removed; then the session is forgotten. Keeping the data keeps the workspace,
    /// PIN, and lockout, so signing in again as the same user asks for the existing PIN.
    func signOut(eraseData: Bool) async {
        let workspaceID: String
        switch state {
        case let .home(id): workspaceID = id
        // The gate offers only keep-data sign-out. Erasing needs Home, so an erase confirmed in an alert that outlived
        // a lock does nothing.
        case let .locked(id, _) where !eraseData: workspaceID = id
        default: return
        }
        guard let accountID = activeAccountID else { return }
        _ = nextOperation()
        let wasRunning = runningWorkspace != nil
        // Leaving the workspace stops its modules, then removes its alerts.
        state = .signingOut
        await leaving?.value
        // Alerts go first: harmless if the app dies here, and none is left for a signed-out account. From a cold-launch
        // gate nothing ran, but alerts from an earlier process may still be waiting.
        if !wasRunning { await modules.accountSignedOut(workspaceID: workspaceID, erased: false) }
        // The session goes before any data does: a crash mid-erase must leave the user signed out, never signed in on a
        // session they asked to end with the account half gone. A session that can't be cleared stops the erase for the
        // same reason. A crash right here keeps the data and the account in the picker.
        do {
            try await sessions.clear()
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
        state = .signedOut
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
        if (try? await sessions.loadAccountID()) == account.accountID { try await sessions.clear() }
        // Before the folder goes, as in signOut.
        await modules.cleanUpExternalData(accountID: account.accountID, workspaceID: account.workspaceID)
        try await setup.eraseAccount(accountID: account.accountID, workspaceID: account.workspaceID)
        await modules.accountSignedOut(workspaceID: account.workspaceID, erased: true)
        await loadRememberedAccounts()
    }

    /// Set when a picker row was tapped, for that sign-in only: it may turn out to be a different WorkOS user.
    private var expectedAccount: (operation: Int, accountID: String)?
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
        let operation = nextOperation()
        firstPIN = nil
        do {
            // Only the account the server confirmed for this session may open its gate, so another user's session cannot reach it.
            if try await sessions.load() != nil, let accountID = try await sessions.loadAccountID(),
               let remembered = try await setup.rememberedAccount(accountID: accountID) {
                guard operation == operationGeneration else { return }
                activeAccountID = remembered.accountID
                activeAccountEmail = remembered.email
                await showGate(accountID: remembered.accountID, workspaceID: remembered.workspaceID, operation: operation)
                return
            }
        } catch {
            if operation == operationGeneration { failSetup(error) }
            return
        }
        guard operation == operationGeneration else { return }
        await retryBootstrap()
    }

    /// Re-reads the persisted lockout so the gate reopens once it has run out.
    func refreshLockout() async {
        guard case let .locked(workspaceID, .lockedOut) = state, let accountID = activeAccountID else { return }
        await showGate(accountID: accountID, workspaceID: workspaceID, operation: operationGeneration)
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
        let operation = nextOperation()
        state = .unlocking(workspaceID: workspaceID)
        do {
            let result = try await setup.unlock(accountID: accountID, workspaceID: workspaceID, pin: pin)
            guard operation == operationGeneration else { return }
            switch result {
            case .unlocked:
                await startWorkspace(accountID: accountID, workspaceID: workspaceID, operation: operation)
            case .wrongPIN:
                state = .locked(workspaceID: workspaceID, feedback: .wrongPIN)
            case .lockedOut(let milliseconds):
                state = .locked(workspaceID: workspaceID, feedback: .lockedOut(retryAfterSeconds: Self.seconds(milliseconds)))
            }
        } catch {
            if operation == operationGeneration { failSetup(error) }
        }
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
        guard let accountID = activeAccountID else { failSetup(nil); return }
        let operation = nextOperation()
        state = .savingPIN
        defer { firstPIN = nil }
        do {
            try await setup.createPIN(accountID: accountID, workspaceID: workspaceID, pin: pin)
        } catch {
            guard operation == operationGeneration else { return }
            if let setupError = error as? LocalSetupError, setupError == .credentialAlreadyExists {
                // Let prepare() mark the account ready before showing the gate. The account is already confirmed, so no network call is needed.
                await prepareLocalAccount(accountID, operation: operation)
            } else {
                failSetup(error)
            }
            return
        }
        guard operation == operationGeneration else { return }
        await startWorkspace(accountID: accountID, workspaceID: workspaceID, operation: operation)
    }

    /// The only path to Home: open the shell database, then run the module-start hook. After an auto-lock the workspace
    /// is still running, so Home comes straight back: the shell database is never reopened (or migrated) under running
    /// modules, and they aren't started twice.
    private func startWorkspace(accountID: String, workspaceID: String, operation: Int) async {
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
        guard operation == operationGeneration else { return }
        do {
            try await openWorkspace(accountID: accountID, workspaceID: workspaceID).value
        } catch {
            guard operation == operationGeneration else { return }
            let setupError = error as? LocalSetupError
            // Only where the last-good copy is the fix (a failed migration, a corrupt database). Elsewhere the live database is
            // fine or newer, and a restore would silently discard everything since the backup (ISA-29 data-safety review).
            let restorable = setupError?.restoreHelps == true
            let hasBackup = restorable ? await setup.hasShellBackup(accountID: accountID, workspaceID: workspaceID) : false
            guard operation == operationGeneration else { return }
            setupFailure = SetupFailure(error: setupError, workspaceID: workspaceID, canRestore: hasBackup)
            state = .localSetupError
            return
        }
        guard operation == operationGeneration else { return }
        // A choice that can't be read keeps the default rather than keeping the user out.
        let chosen = (try? await setup.autoLock(accountID: accountID, workspaceID: workspaceID)) ?? .defaultValue
        guard operation == operationGeneration else { return }
        autoLock = chosen
        // Before the await: a lock during the start cancels this operation but not the start itself.
        workspaceStarts += 1
        runningWorkspace = RunningWorkspace(accountID: accountID, workspaceID: workspaceID, start: workspaceStarts)
        await modules.startModules(accountID: accountID, workspaceID: workspaceID)
        if operation == operationGeneration {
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
    private func showGate(accountID: String, workspaceID: String, operation: Int) async {
        // The lockout read only shapes the message; unlock() re-checks it, so a failed read can safely show an open gate.
        let remaining = try? await setup.lockoutRemaining(accountID: accountID, workspaceID: workspaceID)
        guard operation == operationGeneration else { return }
        state = .locked(workspaceID: workspaceID, feedback: remaining.flatMap { $0 }.map { .lockedOut(retryAfterSeconds: Self.seconds($0)) })
    }

    private static func seconds(_ milliseconds: Int64) -> Int {
        Int((milliseconds + 999) / 1_000)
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
        try await sessions.saveAccountID(identity.accountID)
        activeAccountID = identity.accountID
        activeAccountEmail = identity.email
        await prepareLocalAccount(identity.accountID, email: identity.email, operation: operation)
        // No email this time (the server's lookup failed): Settings uses the one saved earlier, as the picker does.
        if identity.email == nil, operation == operationGeneration, activeAccountID == identity.accountID {
            let saved = await setup.savedEmail(accountID: identity.accountID)
            if operation == operationGeneration, activeAccountID == identity.accountID { activeAccountEmail = saved }
        }
    }

    /// `email` is what this bootstrap's server answer carried; nil (no bootstrap, or none sent) keeps the saved one.
    private func prepareLocalAccount(_ accountID: String, email: String? = nil, operation: Int) async {
        if let expected = expectedAccount {
            expectedAccount = nil
            if expected.operation == operation, expected.accountID != accountID {
                accountMismatchNotice = "You signed in as a different account than the one you chose, so that account opens instead."
            }
        }
        do {
            let result = try await setup.prepare(accountID: accountID, email: email)
            guard operation == operationGeneration else { return }
            switch result {
            case .needsPIN(let workspaceID):
                state = .pinCreation(workspaceID: workspaceID, phase: .create, message: nil)
            case .existingPINRequired(let workspaceID):
                await showGate(accountID: accountID, workspaceID: workspaceID, operation: operation)
            }
        } catch {
            if operation == operationGeneration { failSetup(error) }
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
