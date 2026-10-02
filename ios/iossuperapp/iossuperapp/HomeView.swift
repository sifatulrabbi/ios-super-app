import SwiftUI
import ModuleKit
import ModuleHost

/// Home: the fixed shell items, then a flat grid of enabled modules in name order. Each module tile shows its own startup
/// state, so Home never waits for a module.
struct HomeView: View {
    @Bindable var host: ModuleHost
    @Binding var destination: ShellDestination?
    /// Routes a tapped Notification Center entry, the same way as a tapped iOS notification.
    let openNotification: (String) -> Void

    private let columns = [GridItem(.adaptive(minimum: 140), spacing: 16)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Workspace ready").foregroundStyle(.secondary)
                    LazyVGrid(columns: columns, spacing: 16) {
                        FixedItemTile(title: "Settings", systemImage: "gearshape", identifier: "shellSettings") { destination = .settings }
                        FixedItemTile(title: "Notifications", systemImage: "bell", identifier: "shellNotifications", count: host.notifications.unreadCount) { destination = .notifications }
                    }
                    if let failure = host.loadFailure {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Could not load your modules").font(.headline)
                            Text("Your data was not changed. (\(failure.code.rawValue))").font(.footnote).foregroundStyle(.secondary)
                            Button("Try again") { Task { await host.reload() } }
                                .accessibilityIdentifier("moduleReload")
                        }
                    } else if host.tiles.isEmpty {
                        Text("No modules are enabled. Turn them on in Settings.").foregroundStyle(.secondary)
                    } else {
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(host.tiles) { tile in
                                ModuleTileView(tile: tile, host: host) { destination = .diagnostics(focus: tile.descriptor.id) }
                            }
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Home")
            // Bound to the host, so a module's returnHome() and a module that stops both close its screen.
            // Opening goes through host.open; the navigation stack may only close the screen (its back button).
            .navigationDestination(item: Binding(get: { host.openModule }, set: { if $0 == nil { host.closeScreen() } })) { id in
                if let module = host.module(id), let session = host.session(for: id) {
                    module.makeRootView(session: session)
                        // A module's full screen hides the navigation bar too; the shell's handle stays.
                        .toolbar(host.isFullScreen ? .hidden : .automatic, for: .navigationBar)
                } else {
                    // The module stopped while its screen was being opened.
                    Text("This module is not running.").foregroundStyle(.secondary)
                }
            }
            .navigationDestination(item: $destination) { destination in
                switch destination {
                case .settings: SettingsView(host: host)
                case .diagnostics(let focus): DiagnosticsView(focus: focus)
                case .notifications: NotificationsView(center: host.notifications, moduleNames: Dictionary(host.availableModules.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first }), onOpen: openNotification)
                }
            }
        }
    }
}

/// A shell item that is always on Home, ahead of the modules, and can't be disabled.
private struct FixedItemTile: View {
    let title: String
    let systemImage: String
    let identifier: String
    /// The shell's own count, such as unread notifications. Hidden at zero.
    var count = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: systemImage).font(.largeTitle).accessibilityHidden(true)
                Text(title).font(.headline)
            }
            .frame(maxWidth: .infinity, minHeight: 110)
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        // One VoiceOver stop: "Notifications, 2 unread".
        .accessibilityValue(count > 0 ? "\(count) unread" : "")
        .accessibilityIdentifier(identifier)
        .overlay(alignment: .topTrailing) {
            if count > 0 {
                Text(count > 99 ? "99+" : "\(count)")
                    .font(.caption.bold().monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.red, in: Capsule())
                    .padding(8)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct ModuleTileView: View {
    let tile: ModuleTile
    let host: ModuleHost
    /// Opens Diagnostics at this module.
    let onDiagnostics: () -> Void
    @State private var problem: String?

    var body: some View {
        let id = tile.descriptor.id.rawValue
        let name = tile.descriptor.displayName
        // VoiceOver reads the name, then the status, then what can be done, in that order; the icon is decoration.
        VStack(spacing: 10) {
            Image(systemName: tile.descriptor.systemImage).font(.largeTitle).accessibilityHidden(true)
            Text(name).font(.headline)
            Text(status)
                .font(.footnote)
                .foregroundStyle(isFailed ? .red : .secondary)
                .accessibilityIdentifier("moduleStatus.\(id)")
            if isFailed {
                // An unhealthy module stays on Home with what can be done about it.
                HStack {
                    Button("Retry") {
                        problem = nil
                        host.retry(tile.descriptor.id)
                    }
                    // Named for the module: with more than one failed tile, a bare "Retry" doesn't say which.
                    .accessibilityLabel("Retry \(name)")
                    .accessibilityIdentifier("moduleRetry.\(id)")
                    Button("Diagnostics", action: onDiagnostics)
                        .accessibilityLabel("\(name) diagnostics")
                        .accessibilityIdentifier("moduleDiagnostics.\(id)")
                }
                .buttonStyle(.bordered)
                .font(.caption)
                ClearModuleDataButton(host: host, descriptor: tile.descriptor, problem: $problem)
                    .font(.caption)
                if let problem { Text(problem).font(.caption2).foregroundStyle(.red).accessibilityIdentifier("moduleProblem.\(id)") }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 150)
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            if tile.health == .ready {
                Button { Task { await host.open(tile.descriptor.id) } } label: { Color.clear.contentShape(Rectangle()) }
                    .accessibilityLabel("Open \(name)")
                    .accessibilityIdentifier("moduleOpen.\(id)")
            }
        }
        .overlay(alignment: .topTrailing) {
            if let badge = tile.badge {
                Text("\(badge)")
                    .font(.caption.bold().monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.red, in: Capsule())
                    .padding(8)
                    .accessibilityLabel("\(badge) new")
                    .accessibilityIdentifier("moduleBadge.\(id)")
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = tile.health { return true }
        return false
    }

    private var status: String {
        switch tile.health {
        case .starting: return "Starting…"
        case .ready: return "Ready"
        case .stopping: return "Stopping…"
        case .failed(let failure): return failure.code == .startupTimeout ? "Took too long to start" : "Could not start"
        }
    }
}
