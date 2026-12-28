#if DEBUG
import Foundation
import Observation
import Synchronization
import ModuleKit
import ModuleHost
import BrowserModule
#if FIXTURE_MODULE
import FixtureModule
#endif

/// UI-test wiring with fake WorkOS and Go API adapters. State lives in a fixed folder so it survives a real process restart.
/// Launch arguments: `-ui-test-reset` wipes that folder first; `-ui-test-offline` makes every bootstrap call fail like lost connectivity;
/// `-ui-test-fixture-start <succeed|failOnce|hang>` scripts the fixture module's start; `-ui-test-startup-limit <seconds>` shortens the 30 s module startup limit;
/// `-ui-test-unreadable-module-state` makes reading the enabled modules fail;
/// `-ui-test-notification-permission <granted|denied|notDetermined>` sets the fake iOS permission (default notDetermined;
/// a prompt then answers granted). UI tests never touch the real iOS permission.
/// `-ui-test-shell-migration-fails` makes the next workspace open fail its shell migration (after the backup is taken);
/// `-ui-test-open-latest-notification` holds the newest Notification Center entry as if its iOS alert was just tapped,
/// before the PIN, standing in for the tap itself.
/// `-ui-test-session-rejected` refuses the first bootstrap of the launch and every refresh, so a restored session ends at
/// Home's first session check (ISA-42).
/// `-ui-test-fixture-old-data` leaves the fixture's storage as a storage-version-1 build did, right before its first
/// start in the workspace, so the real migrator brings it to the current version on that start (ISA-46).
/// `-ui-test-fixture-cleanup failOnce` gives the fixture an external cleanup that throws the first time it runs in the
/// launch (ISA-68).
/// The Browser's VPN is never available: turning it on shows the screen that says so (ISA-92).
/// Forgot PIN always uses `FixturePINRecovery`: the code 123456 verifies, any other is incorrect.
@MainActor enum UITestComposition {
    /// `routes` is the app's one notification route, so a tap held here is the one the shell's Home takes.
    static func make(arguments: [String] = ProcessInfo.processInfo.arguments, routes: PendingNotificationRoute) -> (coordinator: RootCoordinator, host: ModuleHost, diagnostics: DiagnosticsService, announcements: UITestAnnouncementLog) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ui-test-fixture", isDirectory: true)
        if arguments.contains("-ui-test-reset") { try? FileManager.default.removeItem(at: base) }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let rootURL = base.appendingPathComponent("LocalStore", isDirectory: true)
        var options = AppModules.Options()
        options.browserProxies = FixtureBrowserProxies()
        #if FIXTURE_MODULE
        if let raw = value(after: "-ui-test-fixture-start", in: arguments), let behavior = FixtureModule.StartScript.Behavior(rawValue: raw) {
            options.fixtureStart = behavior
        }
        if value(after: "-ui-test-fixture-cleanup", in: arguments) == "failOnce" {
            options.fixtureCleanup = failOnceCleanup()
        }
        #endif
        let limit = value(after: "-ui-test-startup-limit", in: arguments).flatMap(Int.init).map { Duration.seconds($0) } ?? .seconds(30)
        let permission: PermissionStatus = switch value(after: "-ui-test-notification-permission", in: arguments) {
        case "granted": .granted
        case "denied": .denied
        default: .notDetermined
        }
        let host = ModuleHost(registry: AppModules.registry(options), startupLimit: limit, loggerSubsystem: "iossuperapp.uitest", systemNotifications: FixtureSystemNotifications(status: permission))
        let diagnostics = DiagnosticsService(host: host, rootURL: rootURL)
        let rejection = FixtureSessionRejection(enabled: arguments.contains("-ui-test-session-rejected"))
        let authSession = AuthSession(
            auth: FixtureAuth(rejection: rejection),
            sessions: FixtureSessions(file: base.appendingPathComponent("session.json"), accountFile: base.appendingPathComponent("session-account.txt")),
            installations: FixtureInstallation(),
            bootstrap: FixtureBootstrap(offline: arguments.contains("-ui-test-offline"), rejection: rejection),
            serverLogout: FixtureServerLogout(offline: arguments.contains("-ui-test-offline"))
        )
        let announcements = UITestAnnouncementLog(forwardingTo: VoiceOverAnnouncer())
        let coordinator = RootCoordinator(
            authSession: authSession,
            setup: LocalAccountSetupService(
                rootURL: rootURL,
                credentialStore: FixturePINCredentials(file: base.appendingPathComponent("pin-credentials.json")),
                extraWorkspaceMigrations: arguments.contains("-ui-test-shell-migration-fails") ? [(identifier: "ui-test-failing-migration", migrate: { @Sendable _ in throw FailingMigration() })] : []
            ),
            modules: ModuleHostStartHook(host: host, rootURL: rootURL, log: diagnostics.log) { workspace in
                // The workspace exists only once the PIN is set, and the host starts the fixture right after this returns.
                if arguments.contains("-ui-test-fixture-old-data") { seedOldFixtureData(rootURL: rootURL, workspaceID: workspace.account.workspaceID) }
                return arguments.contains("-ui-test-unreadable-module-state") ? UnreadableStateWorkspace(base: workspace) as any ModuleWorkspace : workspace
            },
            presentations: UIKitPresentationDismissal(),
            pinRecoveryServices: PINRecoveryServices(client: FixturePINRecovery(), installations: FixtureInstallation()),
            sessionMonitor: SessionMonitor(authSession: authSession),
            log: diagnostics.log,
            announcer: announcements
        )
        if arguments.contains("-ui-test-open-latest-notification") { holdLatestNotification(rootURL: rootURL, in: routes) }
        return (coordinator, host, diagnostics, announcements)
    }

    /// Reads the newest entry of the one UI-test workspace straight from disk, as an iOS tap would carry its IDs.
    private static func holdLatestNotification(rootURL: URL, in routes: PendingNotificationRoute) {
        let accounts = rootURL.appendingPathComponent("Accounts", isDirectory: true)
        guard let workspaceID = (try? FileManager.default.contentsOfDirectory(atPath: accounts.path))?.first(where: ULID.isCanonical) else { return }
        let inbox = ShellModuleWorkspace(rootURL: rootURL, accountID: "ui-test-user", workspaceID: workspaceID).notificationInbox
        Task {
            guard let latest = try? await inbox?.snapshot(limit: 1).entries.first else { return }
            routes.hold(PendingNotification(workspaceID: workspaceID, notificationID: latest.id))
        }
    }

    /// What a storage-version-1 fixture saved after counting to 7: `data-v1/counter.json` holding `{"count":7}`, and no
    /// migration row. Only when the workspace has no fixture folder yet, so it never overwrites data, and a later launch
    /// or unlock with the same flag runs on the migrated copy.
    static func seedOldFixtureData(rootURL: URL, workspaceID: String) {
        let module = WorkspaceLayout.directory(root: rootURL, workspaceID: workspaceID)
            .appendingPathComponent("modules", isDirectory: true)
            .appendingPathComponent("dev.fixture", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: module.path) else { return }
        let folder = module.appendingPathComponent("data-v1", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            try Data(#"{"count":7}"#.utf8).write(to: folder.appendingPathComponent("counter.json"), options: [.atomic, .completeFileProtection])
        } catch {
            // Stops here, at the cause, instead of a UI test later failing on a count of 0.
            assertionFailure("-ui-test-fixture-old-data could not seed the fixture: \(error)")
        }
    }

    /// `-ui-test-fixture-cleanup failOnce`: the fixture's external cleanup throws the first time it runs in this launch
    /// and succeeds after that, so a second Clear Data shows the retry working.
    static func failOnceCleanup() -> @Sendable (AccountContext) async throws -> Void {
        let runs = Mutex(0)
        return { _ in
            if runs.withLock({ $0 += 1; return $0 }) == 1 { throw FixtureCleanupFailed() }
        }
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}

/// UI tests can't hear VoiceOver, so in UI-test mode every announcement is also kept here, and the screens before Home
/// show the list in a small label (`uiTestAnnouncements`): its label is the count and the latest, its value the whole
/// list, one per line (ISA-59). The live announcement is still posted.
@MainActor @Observable final class UITestAnnouncementLog: Announcer {
    private(set) var messages: [String] = []
    private let next: any Announcer

    init(forwardingTo next: any Announcer) { self.next = next }

    func announce(_ message: String) {
        messages.append(message)
        next.announce(message)
    }

    /// "<count>: <latest>", or nil before the first announcement.
    var summary: String? { messages.last.map { "\(messages.count): \($0)" } }
}

/// Stands in for a broken release migration: `-ui-test-shell-migration-fails` registers one that always throws.
private nonisolated struct FailingMigration: Error {}

private struct FixtureBrowserProxies: BrowserProxyProvider {
    func connect() async throws -> BrowserProxy { throw BrowserProxyError.unavailable }
}

/// What `-ui-test-fixture-cleanup failOnce` throws the first time.
struct FixtureCleanupFailed: Error {}

/// The real workspace, except that reading which modules are enabled always fails.
private nonisolated struct UnreadableStateWorkspace: ModuleWorkspace {
    struct Unreadable: Error {}
    let base: ShellModuleWorkspace
    var account: AccountContext { base.account }
    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { throw Unreadable() }
    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { try await base.storageRoot(for: descriptor) }
    func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { base.settingsStorage(for: descriptor) }
    func setEnabled(_ enabled: Bool, for id: ModuleID) async throws { try await base.setEnabled(enabled, for: id) }
    var sessions: any ModuleSessionStore { base.sessions }
}

/// iOS notifications for UI tests: a permission state in memory, and a prompt that answers granted.
private nonisolated final class FixtureSystemNotifications: SystemNotifications, @unchecked Sendable {
    private let lock = NSLock()
    private var current: PermissionStatus

    init(status: PermissionStatus) { current = status }

    func status() async -> PermissionStatus { lock.withLock { current } }

    func requestAuthorization() async throws -> PermissionStatus {
        lock.withLock {
            if current == .notDetermined { current = .granted }
            return current
        }
    }

    func schedule(requestID: String, title: String, body: String, userInfo: [String: String]) async throws {}
    func removeAll(withPrefix prefix: String) async {}
    func remove(requestID: String) async {}
}

/// `-ui-test-session-rejected`: the first bootstrap of this launch is refused, and every refresh is refused. Meant for a
/// launch that restores a saved session, so that first bootstrap is Home's session check and the session ends for good;
/// signing in again then succeeds.
@MainActor private final class FixtureSessionRejection {
    let enabled: Bool
    var rejected = false

    init(enabled: Bool) { self.enabled = enabled }

    /// Whether this bootstrap is the one to refuse.
    func refusesBootstrap() -> Bool {
        guard enabled, !rejected else { return false }
        rejected = true
        return true
    }
}

@MainActor private struct FixtureAuth: AuthProvider {
    let rejection: FixtureSessionRejection
    func signIn() async throws -> AuthTokens {
        AuthTokens(accessToken: "ui-test-access", refreshToken: "ui-test-refresh")
    }
    func refresh(_ token: String) async throws -> AuthTokens {
        // Under the seam every refresh is refused; only the refused bootstrap leads here.
        if rejection.enabled { throw ServerAuthError.unauthorized }
        return AuthTokens(accessToken: "ui-test-access", refreshToken: "ui-test-refresh")
    }
}

@MainActor private struct FixtureSessions: SessionStore {
    let file: URL
    let accountFile: URL
    func save(_ tokens: AuthTokens) async throws { try JSONEncoder().encode(tokens).write(to: file) }
    func load() async throws -> AuthTokens? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try JSONDecoder().decode(AuthTokens.self, from: data)
    }
    func saveAccountID(_ accountID: String?) async throws {
        if let accountID { try Data(accountID.utf8).write(to: accountFile) } else { try? FileManager.default.removeItem(at: accountFile) }
    }
    func loadAccountID() async throws -> String? {
        (try? Data(contentsOf: accountFile)).flatMap { String(data: $0, encoding: .utf8) }
    }
    func clear() async throws {
        try? FileManager.default.removeItem(at: accountFile)
        try? FileManager.default.removeItem(at: file)
    }
}

@MainActor private struct FixtureInstallation: InstallationStore {
    func installationID() async throws -> String { "01ARZ3NDEKTSV4RRFFQ69G5FAV" }
}

@MainActor private struct FixtureBootstrap: BootstrapClient {
    let offline: Bool
    let rejection: FixtureSessionRejection
    func bootstrap(accessToken: String, installationID: String) async throws -> BootstrapIdentity {
        if offline { throw URLError(.notConnectedToInternet) }
        if rejection.refusesBootstrap() { throw ServerAuthError.unauthorized }
        // The fixture email lets UI tests assert the picker and Settings name the account by it (ISA-38).
        return BootstrapIdentity(accountID: "ui-test-user", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", email: "fixture@example.com")
    }
}

/// The server logout (ISA-44) without a server: succeeds, or fails like lost connectivity under `-ui-test-offline`.
@MainActor private struct FixtureServerLogout: ServerLogoutClient {
    let offline: Bool
    func logOut(accessToken: String, installationID: String) async throws {
        if offline { throw URLError(.notConnectedToInternet) }
    }
}

/// Forgot PIN without a server: every start succeeds, and only the code 123456 verifies (000000 and any other code is
/// an incorrect one).
@MainActor private struct FixturePINRecovery: PINRecoveryClient {
    static let code = "123456"

    func start(installationID: String) async throws -> PINRecoveryChallenge {
        PINRecoveryChallenge(challengeID: "01ARZ3NDEKTSV4RRFFQ69G5FAW", expiresAt: Date().addingTimeInterval(600))
    }

    func verify(installationID: String, challengeID: String, code: String) async throws {
        guard code == Self.code else { throw PINRecoveryError.invalidCode }
    }
}

private nonisolated final class FixturePINCredentials: PINCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let file: URL

    init(file: URL) { self.file = file }

    func load(workspaceID: String) throws -> PINCredential? {
        lock.withLock { stored()[workspaceID] }
    }

    func add(_ credential: PINCredential) throws {
        try lock.withLock {
            var values = stored()
            guard values[credential.workspaceID] == nil else { throw LocalSetupError.credentialAlreadyExists }
            values[credential.workspaceID] = credential
            try JSONEncoder().encode(values).write(to: file)
        }
    }

    func replace(_ credential: PINCredential) throws {
        try lock.withLock {
            var values = stored()
            values[credential.workspaceID] = credential
            try JSONEncoder().encode(values).write(to: file)
        }
    }

    func remove(workspaceID: String) throws {
        try lock.withLock {
            var values = stored()
            values[workspaceID] = nil
            try JSONEncoder().encode(values).write(to: file)
        }
    }

    private func stored() -> [String: PINCredential] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: PINCredential].self, from: data)) ?? [:]
    }
}
#endif
