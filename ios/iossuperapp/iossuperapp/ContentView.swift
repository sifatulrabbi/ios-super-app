import SwiftUI

struct ContentView: View {
    @State private var coordinator = RootCoordinator(
        auth: WorkOSAuthProvider(),
        sessions: KeychainSessionStore(),
        installations: KeychainInstallationStore(),
        bootstrap: HTTPBootstrapClient()
    )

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
            case .authenticatedSetup:
                Text("This iPhone is connected").font(.title.bold())
                Text("Account setup is ready. PIN setup comes next.")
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
        .task { await coordinator.restore() }
    }
}
