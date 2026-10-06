import SwiftUI
import UIKit
import ModuleKit
import ModuleHost

/// The unlocked shell (ISA-86): one screen at a time, above the navigation bar. The open module's screen shows over
/// everything; with none open, the top shell screen shows, or Home. No `NavigationStack`: the shell's Back has to ask the
/// module first, forward has to reach it, and nothing may hang a header over the module's screen.
struct ShellView: View {
    @Bindable var host: ModuleHost
    /// The unlocked workspace. This view exists only after the PIN, which is what makes notification taps route after unlock.
    let workspaceID: String
    /// Held outside this view so it survives a lock; see `ShellNavigation`.
    @Bindable var navigation: ShellNavigation
    /// Where a tapped notification waits; Home takes it for this workspace.
    let routes: PendingNotificationRoute
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RootCoordinator.self) private var coordinator
    /// Where keyboard events come from; tests and previews may pass another source.
    var keyboardEvents: any KeyboardEventSource = LiveKeyboardEvents()
    /// Whether the bar shows. Transient: a lock dismisses the keyboard anyway.
    @State private var bar = ShellBarState()
    /// What the screens handed the bar, tagged with the screen they came from (`shellControlsOwner`). Transient: the
    /// rebuilt screen hands its controls again after a lock.
    @State private var reported = ShellControls()

    private struct RouteTrigger: Equatable {
        var pending: PendingNotification?
        var ready: Bool
    }

    /// Which screen shows: a change slides, and the bar uses only controls tagged with the current key. A module's key
    /// includes its session, since a new session means a new screen model, and so new button actions. `nonisolated`: a
    /// plain value the preference tags controls with, not main-actor state.
    private nonisolated enum ScreenKey: Hashable, Sendable {
        case home
        case shell(ShellScreen)
        case module(ModuleID, session: String?)
    }

    private var screenKey: ScreenKey {
        if let id = host.openModule { return .module(id, session: host.session(for: id)?.id) }
        if let top = navigation.top { return .shell(top) }
        return .home
    }

    /// The controls of the screen on show, never those of a screen sliding out or of the one before.
    private var controls: ShellControls { reported.from(screenKey) }

    var body: some View {
        // The bar sits below the screen, not in a bottom safe-area inset over it: a text view (Notes' editor) laid out
        // under the inset got no bottom inset for it, so a long note's last lines stayed hidden under the bar (ISA-70).
        VStack(spacing: 0) {
            ZStack {
                screen
                    .shellControlsOwner(screenKey)
                    .id(screenKey)
                    // The arriving screen slides in from the side its move came from; the leaving one fades.
                    .transition(.asymmetric(insertion: .move(edge: navigation.lastMove == .forward ? .trailing : .leading), removal: .opacity))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(.easeOut(duration: 0.2), value: screenKey)
            // Read once, for the whole stack: a reader inside each screen got the Notes editor's buttons again right after
            // its list had replaced it, so Delete stayed in the bar (found by the Notes bar UI test).
            .onPreferenceChange(ShellControlsKey.self) { value in
                MainActor.assumeIsolated { reported = value }
            }
            // Hidden under a software keyboard, as a tab bar is: otherwise it would ride up on the keyboard and cover the
            // line being typed (seen in Notes, ISA-70). Dismissing the keyboard brings it back.
            if bar.barShows {
                NavigationBar(
                    moduleButtons: controls.visibleButtons,
                    canGoBack: navigation.canGoBack(moduleOpen: host.openModule != nil),
                    selected: host.openModule != nil ? .none : navigation.top == nil ? .home : navigation.top == .recents ? .recents : .none,
                    onBack: goBack,
                    onHome: {
                        // Home leaves whatever is open, straight back to the grid.
                        host.closeScreen()
                        navigation.goHome()
                    },
                    onRecents: {
                        // Recents replaces every shell screen, so nothing stays "open" behind it.
                        host.closeScreen()
                        navigation.showRecents()
                    }
                )
            }
        }
        .background {
            EdgeSwipeInstaller { edge in
                switch edge {
                case .left: goBack()
                case .right: goForward()
                }
            }
        }
        .task { await bar.follow(keyboardEvents) }
        // Only once the return has been decided: a tap that wakes the app arrives before `.active`, where an auto-lock may
        // yet replace Home. Until then the route stays held; if no lock happens, the trigger changes and this runs again;
        // if one does, this view is gone and the route waits for the PIN (ISA-30 review).
        .task(id: RouteTrigger(pending: routes.pending, ready: scenePhase == .active && !coordinator.awaitingReturnDecision)) {
            guard scenePhase == .active, !coordinator.awaitingReturnDecision else { return }
            switch routes.take(forHomeOf: workspaceID) {
            case .none: break
            // Not awaited here: taking the route changes this task's id, which cancels it, and a cancelled route failed
            // to mark the entry read and gave up waiting for the module (found by the ISA-26 relaunch UI test).
            case .route(let id): Task { await route(id) }
            case .otherAccount: showNotifications(notice: "That notification belongs to another account on this iPhone. It will open when that account is unlocked.")
            }
        }
    }

    /// Opens what a notification points at, or the Notification Center with a note when that isn't possible.
    private func route(_ notificationID: String) async {
        switch await host.openNotification(notificationID) {
        case .opened:
            navigation.showOpenedModule(isHome: isHome)
        case .moduleUnavailable:
            showNotifications(notice: "That module isn't available right now, so its notification is shown here.")
        case .notFound:
            showNotifications(notice: "That notification is no longer here.")
        case .abandoned:
            // The account signed out or switched meanwhile (a lock keeps the workspace, so it never lands here); the screen
            // now belongs to someone else's session.
            break
        }
    }

    private func showNotifications(notice: String) {
        guard navigation.showNotifications(isHome: isHome) else { return }
        host.closeScreen()
        host.notifications.notice = notice
    }

    /// False while the PIN gate shows: a late result must not move navigation behind it.
    private var isHome: Bool { coordinator.state == .home(workspaceID: workspaceID) }

    /// The bar's Back and the left-edge swipe.
    private func goBack() {
        navigation.back(moduleOpen: host.openModule != nil, moduleBack: controls.back) { host.closeScreen() }
    }

    /// A right-edge swipe: forward in the open module, when it offers one. Shell screens have no forward.
    private func goForward() {
        guard host.openModule != nil else { return }
        controls.forward?.performIfEnabled()
    }

    @ViewBuilder private var screen: some View {
        if let id = host.openModule {
            if let module = host.module(id), let session = host.session(for: id) {
                module.makeRootView(session: session)
            } else {
                // The module stopped while its screen was being opened.
                Text("This module is not running.").foregroundStyle(.secondary)
            }
        } else if let top = navigation.top {
            shellScreen(top)
        } else {
            HomeView(host: host, open: { navigation.push($0) }, openModule: openFromHome)
        }
    }

    @ViewBuilder private func shellScreen(_ screen: ShellScreen) -> some View {
        switch screen {
        case .settings: SettingsView(host: host) { navigation.push($0) }
        case .permissions: PermissionsView(system: host.systemNotifications)
        case .diagnostics(let focus): DiagnosticsView(focus: focus)
        case .notifications:
            NotificationsView(
                center: host.notifications,
                moduleNames: Dictionary(host.availableModules.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first }),
                onOpen: { id in Task { await route(id) } }
            )
        case .recents:
            RecentsView(host: host) { id in
                Task {
                    await host.open(id)
                    if host.openModule == id { navigation.showOpenedModule(isHome: isHome) }
                }
            }
        case .moduleSettings(let id):
            if host.health(id) == .ready, let module = host.module(id) as? ShellModuleSettingsUI {
                module.makeSettingsView()
            } else {
                Text("This module is not running.").foregroundStyle(.secondary)
            }
        }
    }

    /// A tile's open: the module's screen slides in as a forward move.
    private func openFromHome(_ id: ModuleID) {
        navigation.showOpenedModule(isHome: isHome)
        Task { await host.open(id) }
    }
}

struct SettingsView: View {
    let host: ModuleHost
    /// Opens another shell screen over this one (Permissions, Diagnostics, a module's settings).
    let open: (ShellScreen) -> Void
    @Environment(RootCoordinator.self) private var coordinator
    @State private var savingAutoLock: AutoLock?
    @State private var problem: String?
    /// Choices still being saved, shown right away and locked until the save finishes, so a second tap can't race the first.
    @State private var saving: [ModuleID: Bool] = [:]

    var body: some View {
        Form {
            Section {} header: { ScreenTitle("Settings") }
            if host.loadFailure != nil {
                // Without the saved choices, every toggle would wrongly show off.
                Section {
                    Text("Could not read which modules are on. Nothing was changed.")
                    Button("Try again") { Task { await host.reload() } }
                        .accessibilityIdentifier("settingsReload")
                } header: {
                    Text("Modules")
                }
            } else {
                Section {
                    ForEach(host.availableModules, id: \.id) { descriptor in
                        moduleRow(descriptor)
                    }
                } header: {
                    Text("Modules")
                } footer: {
                    Text("Turning a module off stops it but keeps its data and settings.")
                }
            }
            if let problem {
                Text(problem).foregroundStyle(.red).accessibilityIdentifier("settingsProblem")
            }
            Section {
                // Shows the choice at once and locks until it's saved, like the module toggles; reverts if the save fails.
                Picker("Auto-lock", selection: Binding(get: { savingAutoLock ?? coordinator.autoLock }, set: { value in
                    savingAutoLock = value
                    Task {
                        defer { savingAutoLock = nil }
                        do {
                            try await coordinator.setAutoLock(value)
                        } catch {
                            problem = "Could not save the auto-lock choice. Nothing was changed."
                        }
                    }
                })) {
                    ForEach(AutoLock.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                // A menu, never a pushed list: there is no navigation stack to push onto (ISA-86).
                .pickerStyle(.menu)
                .disabled(savingAutoLock != nil)
                .accessibilityIdentifier("settingsAutoLock")
            } footer: {
                Text("A new launch of the app always asks for your PIN.")
            }
            Section {
                ShellLinkRow(title: "Permissions", identifier: "settingsPermissions") { open(.permissions) }
                ShellLinkRow(title: "Diagnostics", identifier: "settingsDiagnostics") { open(.diagnostics(focus: nil)) }
            }
            SignOutSection(coordinator: coordinator, accountLabel: coordinator.signedInLabel)
        }
    }

    @ViewBuilder private func moduleRow(_ descriptor: ModuleDescriptor) -> some View {
        let id = descriptor.id
        Toggle(isOn: Binding(get: { saving[id] ?? host.isEnabled(id) }, set: { on in
            saving[id] = on
            Task {
                defer { saving[id] = nil }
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
        .disabled(saving[id] != nil)
        .accessibilityIdentifier("moduleEnabled.\(id.rawValue)")
        if host.health(id) == .ready, host.module(id) is any ShellModuleSettingsUI {
            ShellLinkRow(title: "\(descriptor.displayName) settings", identifier: "moduleSettings.\(id.rawValue)") { open(.moduleSettings(id)) }
        }
        ClearModuleDataButton(host: host, descriptor: descriptor, problem: $problem)
    }
}

/// What the app may use, as iOS reports it. It never prompts: a module asks when a real action needs a permission, and a
/// denied permission can only be changed in iOS Settings.
struct PermissionsView: View {
    let system: any SystemNotifications
    @State private var statuses: [SystemPermission: PermissionStatus] = [:]
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            Section {
                ForEach(SystemPermission.allCases, id: \.self) { permission in row(permission) }
            } header: {
                ScreenTitle("Permissions")
            }
        }
        .task { await load() }
        // The user may have changed it in iOS Settings and come back.
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await load() } } }
    }

    private func row(_ permission: SystemPermission) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(Self.name(of: permission))
                    Spacer()
                    Text(statuses[permission].map { Self.label($0) } ?? "Checking…")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("permissionStatus.\(permission.rawValue)")
                }
                switch statuses[permission] {
                case .denied:
                    Button("Open iOS Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .accessibilityIdentifier("permissionOpenSettings.\(permission.rawValue)")
                case .notDetermined:
                    Text("A module will ask when it needs it.").font(.footnote).foregroundStyle(.secondary)
                default:
                    EmptyView()
                }
            }
    }

    private func load() async {
        for permission in SystemPermission.allCases {
            switch permission {
            case .notifications: statuses[permission] = await system.status()
            }
        }
    }

    static func name(of permission: SystemPermission) -> String {
        switch permission {
        case .notifications: "Notifications"
        }
    }

    static func label(_ status: PermissionStatus) -> String {
        switch status {
        case .granted: "Allowed"
        case .denied: "Not allowed"
        case .notDetermined: "Not asked yet"
        }
    }
}

/// The account's Notification Center, newest first. Entries can be marked read or unread; V1 has no delete.
struct NotificationsView: View {
    let center: ShellNotifications
    /// Display names by module ID. A module missing from this build shows its ID instead.
    let moduleNames: [ModuleID: String]
    /// Opens what an entry points at.
    var onOpen: (String) -> Void = { _ in }

    var body: some View {
        // A list in both states, so the title always has its place at the top of the scrolling content.
        List {
            Section {
                if center.entries.isEmpty {
                    ContentUnavailableView("No notifications yet", systemImage: "bell", description: Text("Messages from your modules will appear here."))
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(center.entries) { entry in row(entry) }
                }
            } header: {
                ScreenTitle("Notifications")
            }
        }
        .safeAreaInset(edge: .top) {
            if let notice = center.notice {
                Text(notice).font(.footnote).padding().frame(maxWidth: .infinity, alignment: .leading)
                    .background(.yellow.opacity(0.2))
                    .accessibilityIdentifier("notificationsNotice")
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let problem = center.problem {
                Text(problem).font(.footnote).foregroundStyle(.red).padding().accessibilityIdentifier("notificationsProblem")
            }
        }
        // The note explains one routing outcome; it doesn't outlive the visit.
        .onDisappear { center.notice = nil }
    }

    private func row(_ entry: NotificationRecord) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(entry.isRead ? Color.clear : Color.accentColor)
                .frame(width: 10, height: 10)
                .padding(.top, 6)
                .accessibilityHidden(true)
            Button { onOpen(entry.id) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title).font(entry.isRead ? .body : .body.bold())
                        // The dot and bold weight are visual only; VoiceOver hears the state with the title.
                        .accessibilityLabel(entry.isRead ? entry.title : "Unread: \(entry.title)")
                        .accessibilityIdentifier("notificationTitle")
                    if !entry.body.isEmpty {
                        Text(entry.body).font(.subheadline).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 4) {
                        Text(moduleNames[entry.moduleID] ?? entry.moduleID.rawValue)
                        Text("·").accessibilityHidden(true)
                        Text(Date(timeIntervalSince1970: Double(entry.createdAtMilliseconds) / 1_000), format: .relative(presentation: .named))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("notificationOpen")
            Button(entry.isRead ? "Mark as unread" : "Mark as read") {
                Task { await center.setRead(!entry.isRead, id: entry.id) }
            }
            .font(.caption)
            .buttonStyle(.borderless)
            // Each row has one; the title says which entry it changes.
            .accessibilityLabel(entry.isRead ? "Mark \(entry.title) as unread" : "Mark \(entry.title) as read")
            .accessibilityIdentifier(entry.isRead ? "notificationMarkUnread" : "notificationMarkRead")
        }
        .accessibilityElement(children: .contain)
    }
}

/// Open module sessions, most recently used first. Closing one keeps the module enabled and its data intact.
struct RecentsView: View {
    let host: ModuleHost
    let onOpen: (ModuleID) -> Void

    var body: some View {
        // A list in both states, so the title always has its place at the top of the scrolling content.
        List {
            Section {
                if host.recents.isEmpty {
                    ContentUnavailableView("Nothing open", systemImage: "clock", description: Text("Modules you open will appear here."))
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(host.recents) { record in row(record) }
                }
            } header: {
                ScreenTitle("Recents")
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let problem = host.sessionProblem {
                Text(problem).font(.footnote).foregroundStyle(.red).padding()
            }
        }
    }

    private func row(_ record: ModuleSessionRecord) -> some View {
        let descriptor = host.availableModules.first { $0.id == record.moduleID }
        return HStack {
            Button { onOpen(record.moduleID) } label: {
                HStack(spacing: 12) {
                    Image(systemName: descriptor?.systemImage ?? "square").font(.title2).accessibilityHidden(true)
                    VStack(alignment: .leading) {
                        Text(descriptor?.displayName ?? record.moduleID.rawValue).font(.headline)
                        if let title = record.activityTitle {
                            Text(title).font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityIdentifier("recentTitle.\(record.moduleID.rawValue)")
                        }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("recentOpen.\(record.moduleID.rawValue)")
            Button { Task { await host.closeSession(record.id) } } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Close \(descriptor?.displayName ?? "session")")
            .accessibilityIdentifier("recentClose.\(record.moduleID.rawValue)")
        }
    }
}
