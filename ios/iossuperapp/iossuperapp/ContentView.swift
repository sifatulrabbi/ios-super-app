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
            case .home:
                Text("Home").font(.largeTitle.bold())
                Text("Workspace ready")
            case .existingPINRequired:
                Text("Existing PIN required").font(.title.bold())
                Text("This workspace is safe. PIN unlock arrives in the next step; setup will not replace your PIN.")
            case .localSetupError:
                Text("Could not finish local setup").font(.title.bold())
                Text("Your workspace and PIN were not reset. Please try again.")
                Button("Retry") { Task { await coordinator.retryBootstrap() } }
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
    }
}
