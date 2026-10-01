import SwiftUI
import ModuleKit
import ModuleHost

/// The unlocked shell: Home or Recents above a bottom bar that stays visible while a module's screen is open.
/// A custom bar rather than a `TabView`: a tab view keeps one stack per tab, so the shell couldn't own the single visible
/// module screen or guarantee its controls.
struct ShellView: View {
    enum Tab { case home, recents }

    @Bindable var host: ModuleHost
    @State private var tab: Tab = .home
    @State private var destination: ShellDestination?

    var body: some View {
        Group {
            switch tab {
            case .home: HomeView(host: host, destination: $destination)
            case .recents: RecentsView()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ShellBar(tab: tab) {
                // Home leaves whatever is open, straight back to the grid.
                host.openModule = nil
                destination = nil
                tab = .home
            } onRecents: {
                tab = .recents
            }
        }
    }
}

/// The shell's own screens, reached from Home's fixed items.
enum ShellDestination: Hashable, Identifiable {
    case settings
    case notifications
    var id: Self { self }
}

private struct ShellBar: View {
    let tab: ShellView.Tab
    let onHome: () -> Void
    let onRecents: () -> Void

    var body: some View {
        HStack {
            barButton("Home", systemImage: "house", selected: tab == .home, identifier: "shellHome", action: onHome)
            barButton("Recents", systemImage: "clock", selected: tab == .recents, identifier: "shellRecents", action: onRecents)
        }
        .padding(.top, 8)
        .background(.bar)
    }

    private func barButton(_ title: String, systemImage: String, selected: Bool, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage).font(.title3)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(selected ? Color.accentColor : .secondary)
        }
        .accessibilityIdentifier(identifier)
    }
}

struct SettingsView: View {
    let host: ModuleHost
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                ForEach(host.availableModules, id: \.id) { descriptor in
                    moduleRow(descriptor)
                }
            } header: {
                Text("Modules")
            } footer: {
                Text("Turning a module off stops it but keeps its data and settings.")
            }
            if let problem {
                Text(problem).foregroundStyle(.red).accessibilityIdentifier("settingsProblem")
            }
        }
        .navigationTitle("Settings")
    }

    @ViewBuilder private func moduleRow(_ descriptor: ModuleDescriptor) -> some View {
        let id = descriptor.id
        Toggle(isOn: Binding(get: { host.isEnabled(id) }, set: { on in
            Task {
                do {
                    try await host.setEnabled(on, for: id)
                    problem = nil
                } catch {
                    problem = "Could not save that change. Nothing was changed."
                }
            }
        })) {
            Label(descriptor.displayName, systemImage: descriptor.systemImage)
        }
        .accessibilityIdentifier("moduleEnabled.\(id.rawValue)")
        if host.health(id) == .ready, let module = host.module(id) as? ShellModuleSettingsUI {
            NavigationLink("\(descriptor.displayName) settings") { module.makeSettingsView() }
                .accessibilityIdentifier("moduleSettings.\(id.rawValue)")
        }
    }
}

/// Placeholder until ISA-10 builds the per-account Notification Center.
struct NotificationsView: View {
    var body: some View {
        ContentUnavailableView("No notifications yet", systemImage: "bell", description: Text("Messages from your modules will appear here."))
            .navigationTitle("Notifications")
    }
}

/// Placeholder until the Recents slice of ISA-9.
struct RecentsView: View {
    var body: some View {
        NavigationStack {
            ContentUnavailableView("Nothing open", systemImage: "clock", description: Text("Modules you open will appear here."))
                .navigationTitle("Recents")
        }
    }
}
