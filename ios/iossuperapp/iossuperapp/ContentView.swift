import SwiftUI
import ModuleKit
import ModuleHost

struct ContentView: View {
    @State private var pinInput = ""
    @State private var coordinator: RootCoordinator
    @State private var host: ModuleHost
    @State private var diagnostics: DiagnosticsService
    @State private var navigations = ShellNavigationStore()
    /// Scene phases and memory warnings, passed on to the coordinator and the modules in order.
    @State private var lifecycle: AppLifecycle
    @Environment(\.scenePhase) private var scenePhase
    /// iOS's notification delegate, owned by the app's entry point; its route is the one Home takes taps from.
    private let notifications: NotificationPresenter
    #if DEBUG
    /// UI-test mode only: what was announced to VoiceOver, shown before Home so a UI test can read it.
    @State private var announcements: UITestAnnouncementLog?
    #endif

    init(notifications: NotificationPresenter) {
        self.notifications = notifications
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-test-pin-flow") {
            let composition = UITestComposition.make(routes: notifications.routes)
            _coordinator = State(initialValue: composition.coordinator)
            _host = State(initialValue: composition.host)
            _lifecycle = State(initialValue: AppLifecycle(coordinator: composition.coordinator, modules: composition.host, backgroundTasks: UIKitBackgroundTasks()))
            Self.logFailures(of: composition.host, to: composition.diagnostics.log)
            _diagnostics = State(initialValue: composition.diagnostics)
            _announcements = State(initialValue: composition.announcements)
            return
        }
        #endif
        let rootURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LocalStore", isDirectory: true)
        let host = ModuleHost(registry: AppModules.registry(), loggerSubsystem: Bundle.main.bundleIdentifier ?? "iossuperapp", systemNotifications: UserNotificationsAdapter())
        _host = State(initialValue: host)
        let diagnostics = DiagnosticsService(host: host, rootURL: rootURL)
        Self.logFailures(of: host, to: diagnostics.log)
        _diagnostics = State(initialValue: diagnostics)
        let installations = KeychainInstallationStore()
        let authSession = AuthSession(
            auth: WorkOSAuthProvider(),
            sessions: KeychainSessionStore(),
            installations: installations,
            bootstrap: HTTPBootstrapClient(),
            serverLogout: HTTPServerLogoutClient(apiURL: AppConfiguration.apiURL)
        )
        let coordinator = RootCoordinator(
            authSession: authSession,
            setup: LocalAccountSetupService(rootURL: rootURL, credentialStore: KeychainPINCredentialStore()),
            modules: ModuleHostStartHook(host: host, rootURL: rootURL, log: diagnostics.log),
            presentations: UIKitPresentationDismissal(),
            pinRecoveryServices: PINRecoveryServices(client: HTTPPINRecoveryClient(authSession: authSession, apiURL: AppConfiguration.apiURL), installations: installations),
            sessionMonitor: SessionMonitor(authSession: authSession),
            log: diagnostics.log,
            announcer: VoiceOverAnnouncer()
        )
        _coordinator = State(initialValue: coordinator)
        _lifecycle = State(initialValue: AppLifecycle(coordinator: coordinator, modules: host, backgroundTasks: UIKitBackgroundTasks()))
    }

    var body: some View {
        Group {
            if case let .home(workspaceID) = coordinator.state {
                // Only Home draws the shell; its navigation survives a lock in `navigations`, and the coordinator closes
                // whatever it presented as the gate appears.
                ShellView(host: host, workspaceID: workspaceID, navigation: navigations.navigation(for: coordinator.runningWorkspace), routes: notifications.routes)
                    .environment(diagnostics)
                    .environment(coordinator)
            } else if let recovery = coordinator.pinRecovery {
                // Set only while the PIN gate is up; it takes the gate's place until it finishes or is cancelled.
                PINRecoveryView(flow: recovery, coordinator: coordinator)
            } else {
                gate
            }
        }
        #if DEBUG
        // An inset, not an overlay, so it never covers (or takes a tap meant for) a control. Kept off Home and its shell.
        .safeAreaInset(edge: .top) {
            if let summary = announcements?.summary, !showsHome {
                Text(summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityValue(announcements?.messages.joined(separator: "\n") ?? "")
                    .accessibilityIdentifier("uiTestAnnouncements")
            }
        }
        #endif
        .preferredColorScheme(.dark)
        .task { await coordinator.restore() }
        .task(id: coordinator.state) {
            await coordinator.waitOutLockout { try await Task.sleep(for: .seconds($0)) }
        }
        .onChange(of: coordinator.state, initial: true) { _, state in
            if case .home = state { notifications.setUnlocked(true) } else { notifications.setUnlocked(false) }
            if case .localSetupError = state {
                let code = coordinator.setupFailure?.error.map(DiagnosticLog.Code.init) ?? .localSetupError
                let workspaceID = coordinator.setupFailure?.workspaceID
                Task { await diagnostics.log.record(.error, .setup, code, workspaceID: workspaceID) }
            }
        }
        .onChange(of: host.sessionProblem) { _, problem in
            let workspaceID = host.account?.workspaceID
            if problem != nil { Task { await diagnostics.log.record(.warning, .session, .sessionProblem, workspaceID: workspaceID) } }
        }
        .onChange(of: scenePhase) { _, phase in lifecycle.scenePhaseChanged(to: phase) }
    }

    private var showsHome: Bool {
        if case .home = coordinator.state { return true }
        return false
    }

    /// What Diagnostics shows as recent errors: the host reports each failed start once, and it is logged as a code.
    private static func logFailures(of host: ModuleHost, to log: DiagnosticLog) {
        host.onModuleFailure = { id, failure, account in
            Task { await log.record(.error, .module, DiagnosticLog.Code(failure.code), moduleID: id, workspaceID: account.workspaceID) }
        }
    }

    /// Everything before Home: sign-in, PIN creation, the PIN gate, and setup errors.
    private var gate: some View {
        VStack(spacing: 20) {
            if let notice = coordinator.accountMismatchNotice {
                Text(notice).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .accessibilityIdentifier("accountMismatchNotice")
            }
            switch coordinator.state {
            case .signedOut:
                AccountPickerView(coordinator: coordinator)
            case .authenticating:
                ProgressView("Signing in…")
            case .bootstrapping:
                ProgressView("Registering this iPhone…")
            case .pinCreation(_, let phase, let message):
                Text(phase == .create ? "Create your app PIN" : "Confirm your app PIN").font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Use exactly six digits. This PIN protects the app interface, not local data encryption.")
                SecureField("Six-digit PIN", text: $pinInput)
                    .keyboardType(.numberPad)
                    .textContentType(.newPassword)
                    .frame(maxWidth: 240)
                    .multilineTextAlignment(.center)
                    .pinEntryAccessibility(label: phase == .create ? "New app PIN" : "Confirm app PIN", input: pinInput)
                    .accessibilityIdentifier("pinEntry")
                if let message { Text(message).foregroundStyle(.red) }
                Button(phase == .create ? "Continue" : "Create PIN") {
                    let submitted = pinInput
                    pinInput = ""
                    Task { await coordinator.submitPIN(submitted) }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("pinSubmit")
            case .savingPIN:
                ProgressView("Creating your workspace…")
            case .locked(_, let feedback):
                Text("Enter your app PIN").font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                SecureField("Six-digit PIN", text: $pinInput)
                    .keyboardType(.numberPad)
                    .textContentType(.password)
                    .frame(maxWidth: 240)
                    .multilineTextAlignment(.center)
                    .disabled(feedback?.isLockedOut == true)
                    .pinEntryAccessibility(label: "App PIN", input: pinInput)
                    .accessibilityIdentifier("unlockPINEntry")
                if let feedback {
                    Text(feedback.message)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("unlockFeedback")
                }
                Button("Unlock") {
                    let submitted = pinInput
                    pinInput = ""
                    Task { await coordinator.submitUnlockPIN(submitted) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(feedback?.isLockedOut == true)
                .accessibilityIdentifier("unlockSubmit")
                // Also during a lockout: recovery is the way past one without waiting (ISA-41).
                Button("Forgot PIN?") { coordinator.startPINRecovery() }
                    .font(.footnote)
                    .accessibilityIdentifier("forgotPIN")
                // Keeps this account's data; signing in as it again asks for this PIN.
                Button("Use another account") { Task { await coordinator.signOut(eraseData: false) } }
                    .font(.footnote)
                    .accessibilityIdentifier("gateUseAnotherAccount")
            case .unlocking:
                ProgressView("Checking PIN…")
            case .startingWorkspace:
                ProgressView("Opening your workspace…")
            case .home:
                EmptyView()
            case .signingOut:
                ProgressView("Signing out…")
            case .localSetupError:
                SetupRecoveryView(
                    failure: coordinator.setupFailure,
                    account: coordinator.failedAccount.map { AccountContext(workosUserID: $0.accountID, workspaceID: $0.workspaceID) },
                    diagnostics: diagnostics
                ) {
                    Task { await coordinator.restore() }
                } onRestore: {
                    let workspaceID = coordinator.setupFailure?.workspaceID
                    let restored = await coordinator.restoreShellBackup()
                    await diagnostics.log.record(restored ? .info : .error, .setup, restored ? .restoreSucceeded : .restoreFailed, workspaceID: workspaceID)
                }
            case .recoverableError:
                Text("Could not finish setup").font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Check your connection and try again.")
                Button("Retry") { Task { await coordinator.retryBootstrap() } }
                    .buttonStyle(.borderedProminent)
                Button("Sign in again") { Task { await coordinator.signIn() } }
            case .signInRequired:
                Text("Sign in again").font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                if let notice = coordinator.sessionEndedNotice {
                    Text(notice).accessibilityIdentifier("sessionEndedNotice")
                } else {
                    Text("Your session could not be verified.")
                }
                Button("Sign in") { Task { await coordinator.signIn() } }
                    .buttonStyle(.borderedProminent)
            case .serverRejected:
                Text("Server could not verify this session").font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Sign-in worked, but this iPhone could not be registered. Please try again later.")
                Button("Retry registration") { Task { await coordinator.retryBootstrap() } }
                    .buttonStyle(.borderedProminent)
            }
        }
        .multilineTextAlignment(.center)
        .padding(28)
    }
}
