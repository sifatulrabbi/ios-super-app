import SwiftUI

/// What the user sees when local setup or opening the workspace fails: what happened, that nothing was deleted, and what
/// can be done. It never deletes anything; restoring moves the current database aside and is confirmed first.
struct SetupRecoveryView: View {
    let failure: RootCoordinator.SetupFailure?
    let diagnostics: DiagnosticsService
    let onRetry: () -> Void
    let onRestore: () async -> Void
    @State private var confirmingRestore = false
    @State private var restoring = false
    @State private var exportFile: URL?

    var body: some View {
        VStack(spacing: 16) {
            Text("Could not open your workspace").font(.title.bold()).multilineTextAlignment(.center)
            Text(Self.explanation(for: failure?.error)).multilineTextAlignment(.center)
            Text("Nothing was deleted.").font(.callout.bold())
            Text("Code: \(failure?.code ?? "local_setup_error")")
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("setupFailureCode")
            Button("Try again", action: onRetry)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("setupRetry")
            if failure?.canRestore == true {
                Button("Restore last backup") { confirmingRestore = true }
                    .disabled(restoring)
                    .accessibilityIdentifier("setupRestore")
            }
            if let code = failure?.restoreFailedCode {
                Text("The backup could not be restored (\(code)). Your data is unchanged.")
                    .font(.footnote).foregroundStyle(.red)
                    .accessibilityIdentifier("setupRestoreFailed")
            }
            if let exportFile {
                ShareLink(item: exportFile) { Label("Export diagnostics", systemImage: "square.and.arrow.up") }
                    .accessibilityIdentifier("setupExport")
            }
        }
        .padding(28)
        .alert("Restore last backup?", isPresented: $confirmingRestore) {
            Button("Restore") {
                restoring = true
                Task {
                    await onRestore()
                    restoring = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This puts back the copy saved before the last update. Changes made since then are not in it. The current copy is kept aside on this iPhone, not deleted.")
        }
        .task {
            exportFile = try? DiagnosticExport.write(await diagnostics.report())
        }
        .onDisappear { DiagnosticExport.remove() }
    }

    /// A plain explanation per failure. Codes stay in the report; this is for the person holding the phone.
    static func explanation(for error: LocalSetupError?) -> String {
        switch error {
        case .shellMigrationFailed:
            "An update couldn't bring your workspace up to date, so it was left as it was."
        case .shellBackupFailed:
            "There wasn't enough free space to save a copy before updating your workspace, so the update wasn't attempted. Free up some space and try again."
        case .shellNewerThanApp:
            "Your workspace was updated by a newer version of this app. Update the app to open it."
        case .damagedWorkspace:
            "Your workspace couldn't be read."
        default:
            "Something went wrong while opening your workspace."
        }
    }
}
