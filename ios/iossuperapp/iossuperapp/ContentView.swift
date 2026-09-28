import SwiftUI

struct ContentView: View {
    @State private var pinInput = ""
    @State private var coordinator: RootCoordinator

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-test-pin-flow") {
            _coordinator = State(initialValue: UITestComposition.makeCoordinator())
            return
        }
        #endif
        _coordinator = State(initialValue: RootCoordinator(
            auth: WorkOSAuthProvider(),
            sessions: KeychainSessionStore(),
            installations: KeychainInstallationStore(),
            bootstrap: HTTPBootstrapClient(),
            setup: LocalAccountSetupService(
                rootURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LocalStore", isDirectory: true),
                credentialStore: KeychainPINCredentialStore()
            )
        ))
    }

    var body: some View {
        VStack(spacing: 20) {
            switch coordinator.state {
            case .signedOut:
                Text("iOS Super App").font(.largeTitle.bold())
                Text("Sign in to prepare this iPhone.")
                Button("Sign in or create account") { Task { await coordinator.signIn() } }
                    .buttonStyle(.borderedProminent)
            case .authenticating:
                ProgressView("Signing in…")
            case .bootstrapping:
                ProgressView("Registering this iPhone…")
            case .pinCreation(_, let phase, let message):
                Text(phase == .create ? "Create your app PIN" : "Confirm your app PIN").font(.title.bold())
                Text("Use exactly six digits. This PIN protects the app interface, not local data encryption.")
                SecureField("Six-digit PIN", text: $pinInput)
                    .keyboardType(.numberPad)
                    .textContentType(.newPassword)
                    .frame(maxWidth: 240)
                    .multilineTextAlignment(.center)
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
                SecureField("Six-digit PIN", text: $pinInput)
                    .keyboardType(.numberPad)
                    .textContentType(.password)
                    .frame(maxWidth: 240)
                    .multilineTextAlignment(.center)
                    .disabled(feedback?.isLockedOut == true)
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
            case .unlocking:
                ProgressView("Checking PIN…")
            case .startingWorkspace:
                ProgressView("Opening your workspace…")
            case .home:
                Text("Home").font(.largeTitle.bold())
                Text("Workspace ready")
            case .localSetupError:
                Text("Could not finish local setup").font(.title.bold())
                Text("Your workspace and PIN were not reset. Please try again.")
                Button("Retry") { Task { await coordinator.restore() } }
                    .buttonStyle(.borderedProminent)
            case .recoverableError:
                Text("Could not finish setup").font(.title.bold())
                Text("Check your connection and try again.")
                Button("Retry") { Task { await coordinator.retryBootstrap() } }
                    .buttonStyle(.borderedProminent)
                Button("Sign in again") { Task { await coordinator.signIn() } }
            case .signInRequired:
                Text("Sign in again").font(.title.bold())
                Text("Your session could not be verified.")
                Button("Sign in") { Task { await coordinator.signIn() } }
                    .buttonStyle(.borderedProminent)
            case .serverRejected:
                Text("Server could not verify this session").font(.title.bold())
                Text("Sign-in worked, but this iPhone could not be registered. Please try again later.")
                Button("Retry registration") { Task { await coordinator.retryBootstrap() } }
                    .buttonStyle(.borderedProminent)
            }
        }
        .multilineTextAlignment(.center)
        .padding(28)
        .preferredColorScheme(.dark)
        .task { await coordinator.restore() }
        .task(id: coordinator.state) {
            // Wait out a lockout on screen, then ask the coordinator to re-check the persisted state.
            guard case let .locked(_, .lockedOut(seconds)) = coordinator.state else { return }
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await coordinator.refreshLockout()
        }
    }
}

extension RootCoordinator.UnlockFeedback {
    var isLockedOut: Bool {
        if case .lockedOut = self { return true }
        return false
    }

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
