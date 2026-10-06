import SwiftUI
import ModuleKit
import ModuleHost

/// Builds reports for the open workspace. Lives in the environment so any screen can show Diagnostics.
@MainActor @Observable final class DiagnosticsService {
    private let host: ModuleHost
    private let rootURL: URL
    private let collector: DiagnosticsCollector
    /// The app's one diagnostic log, next to the local store (`Application Support/Diagnostics`, or the UI-test folder).
    let log: DiagnosticLog

    init(host: ModuleHost, rootURL: URL, collector: DiagnosticsCollector = DiagnosticsCollector(app: DiagnosticsCollector.currentApp)) {
        self.host = host
        self.rootURL = rootURL
        self.collector = collector
        log = DiagnosticLog(directory: rootURL.deletingLastPathComponent().appendingPathComponent("Diagnostics", isDirectory: true))
    }

    /// For the open workspace, or for `account` when none is open yet (the recovery screen, before the host starts), so
    /// the shell section is in the report exactly when the shell database is what failed.
    func report(account fallback: AccountContext? = nil) async -> DiagnosticReport {
        let account = host.account ?? fallback
        let workspace = account.map { ShellModuleWorkspace(rootURL: rootURL, accountID: $0.workosUserID, workspaceID: $0.workspaceID) }
        return await collector.collect(modules: host.moduleStatuses, account: account, workspace: workspace, log: log)
    }
}

/// What the app knows about itself, this account, and its modules: no Xcode needed, nothing private shown.
struct DiagnosticsView: View {
    /// A module to scroll to, when opened from that module's tile.
    var focus: ModuleID?
    @Environment(DiagnosticsService.self) private var diagnostics
    @State private var report: DiagnosticReport?
    @State private var exportFile: URL?
    /// Whether the share sheet shows. Transient: a lock closes sheets anyway.
    @State private var sharing = false

    var body: some View {
        ScrollViewReader { proxy in
            List {
                Section {} header: { ScreenTitle("Diagnostics") }
                if let report {
                    content(report)
                } else {
                    ProgressView().accessibilityLabel("Loading diagnostics")
                }
            }
            // One JSON file, already redacted and capped; there's no upload service in V1. Dimmed until it is written.
            .shellBarButtons([
                ShellBarButton(id: "diagnosticsExport", systemImage: "square.and.arrow.up", label: "Export", isEnabled: exportFile != nil) { sharing = true },
            ])
            .sheet(isPresented: $sharing) {
                if let exportFile { ShareSheet(items: [exportFile]) }
            }
            .task(id: report) {
                exportFile = report.flatMap { try? DiagnosticExport.write($0) }
            }
            .onDisappear { DiagnosticExport.remove() }
            .task {
                report = await diagnostics.report()
                if let focus {
                    // Let the rows lay out first; scrolling to a row that doesn't exist yet does nothing.
                    await Task.yield()
                    proxy.scrollTo(focus.rawValue, anchor: .top)
                }
            }
            .refreshable { report = await diagnostics.report() }
        }
    }

    @ViewBuilder private func content(_ report: DiagnosticReport) -> some View {
        Section("App") {
            row("Version", "\(report.app.version) (\(report.app.build))")
            row("System", report.app.os)
        }
        if let account = report.account {
            Section("Account") {
                row("Workspace", account.workspaceID)
                row("User", "…\(account.userIDSuffix)")
            }
        }
        if !report.problems.isEmpty {
            Section("Problems") {
                ForEach(report.problems, id: \.self) { Text($0).font(.footnote.monospaced()) }
            }
            .accessibilityIdentifier("diagnosticsProblems")
        }
        Section("Modules") {
            ForEach(report.modules, id: \.id) { module in
                VStack(alignment: .leading, spacing: 4) {
                    Text(module.name).font(.headline)
                    Text("\(module.id) · v\(module.releaseVersion) · storage schema \(module.storageSchemaVersion)").font(.caption).foregroundStyle(.secondary)
                    Text(module.failureCode.map { "\(module.health): \($0)" } ?? module.health)
                        .accessibilityIdentifier("diagnosticsHealth.\(module.id)")
                    Text(module.storageBytes.map { "Storage: \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))" } ?? "Storage: none yet")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .id(module.id)
            }
        }
        if let shell = report.shell {
            Section("Shell database") {
                row("Size", ByteCountFormatter.string(fromByteCount: shell.databaseBytes, countStyle: .file))
                row("Migrations", shell.migrations.last ?? "none")
                row("Backup marker", shell.backupMarker)
            }
        }
        Section("Recent errors") {
            if report.recentErrors.isEmpty {
                Text("None").foregroundStyle(.secondary)
            }
            ForEach(Array(report.recentErrors.enumerated()), id: \.offset) { _, entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(entry.category.rawValue): \(entry.code)").font(.footnote.monospaced())
                        .accessibilityIdentifier("diagnosticsRecentError")
                    if let moduleID = entry.moduleID { Text(moduleID).font(.caption).foregroundStyle(.secondary) }
                    Text(Date(timeIntervalSince1970: Double(entry.time) / 1_000), format: .dateTime).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        Section("Module migrations") {
            if report.migrations.isEmpty {
                Text("None").foregroundStyle(.secondary)
            }
            ForEach(Array(report.migrations.enumerated()), id: \.offset) { _, migration in
                Text(Self.label(for: migration))
                    .font(.footnote.monospaced())
            }
        }
    }

    /// Clear Data closes a module's journal rows as failed(cleared); that's history, not an error, so it reads "cleared".
    static func label(for migration: DiagnosticReport.Migration) -> String {
        let outcome = migration.errorCode == "cleared" ? "cleared" : migration.state + (migration.errorCode.map { " (\($0))" } ?? "")
        return "\(migration.moduleID) v\(migration.fromSchema)→v\(migration.toSchema): \(outcome)"
    }

    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent(label) { Text(value).font(.footnote.monospaced()).textSelection(.enabled) }
    }
}

/// iOS's share sheet, for a bar button (a `ShareLink` is a view of its own and can't be one).
private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// "Clear … data…" with its destructive confirmation, shared by Settings and a failed module's tile.
struct ClearModuleDataButton: View {
    let host: ModuleHost
    let descriptor: ModuleDescriptor
    /// Where the outcome is reported; nil after success.
    @Binding var problem: String?
    @State private var confirming = false
    @State private var clearing = false

    var body: some View {
        Button("Clear \(descriptor.displayName) data…", role: .destructive) { confirming = true }
            .disabled(clearing)
            .accessibilityIdentifier("moduleClearData.\(descriptor.id.rawValue)")
            // An alert, not a confirmation dialog: on iOS 26 a dialog becomes a popover without Cancel, and this can't be undone.
            .alert("Clear \(descriptor.displayName) data?", isPresented: $confirming) {
                Button("Clear data", role: .destructive) { clear() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes everything \(descriptor.displayName) stored for this account, including its settings. There is no backup, and it can't be undone.")
            }
    }

    private func clear() {
        clearing = true
        Task {
            defer { clearing = false }
            do {
                try await host.clearData(for: descriptor.id)
                problem = nil
            } catch ModuleHost.ClearDataError.moduleWouldNotStop {
                problem = "\(descriptor.displayName) did not stop, so its data was kept. Try again later."
            } catch ModuleHost.ClearDataError.stillClearing {
                problem = "Still clearing \(descriptor.displayName) data. It will start again when that's done."
            } catch ModuleHost.ClearDataError.interrupted {
                problem = "Clearing \(descriptor.displayName) data was interrupted. Nothing was removed."
            } catch ModuleHost.ClearDataError.externalCleanupIncomplete {
                // The host already reported it, and Diagnostics lists it; clearing again retries the part that failed.
                problem = Self.externalCleanupMessage(descriptor.displayName)
            } catch {
                problem = "Could not clear \(descriptor.displayName) data."
            }
        }
    }

    /// The module's own data is gone and it restarted; only what it keeps elsewhere for the account may remain.
    static func externalCleanupMessage(_ name: String) -> String {
        "\(name) data was cleared, but some of its data stored elsewhere on this iPhone could not be removed. Clear again to retry."
    }
}
