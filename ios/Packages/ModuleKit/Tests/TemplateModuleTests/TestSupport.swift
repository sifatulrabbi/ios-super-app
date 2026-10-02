import Foundation
import Synchronization
import ModuleKit
import ModuleHost

// Small in-memory stand-ins for the shell, built only from public API, so this test target can be copied with the module.

/// The shell's `module_settings` row for one module, in memory.
final class MemorySettingsStorage: ModuleSettingsStorage {
    private let stored: Mutex<StoredModuleSettings?>
    init(_ initial: StoredModuleSettings? = nil) { stored = Mutex(initial) }
    var current: StoredModuleSettings? { stored.withLock { $0 } }
    func load() async throws -> StoredModuleSettings? { stored.withLock { $0 } }
    func save(_ settings: StoredModuleSettings) async throws { stored.withLock { $0 = settings } }
    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool {
        stored.withLock {
            guard $0 == expected else { return false }
            $0 = settings
            return true
        }
    }
}

/// A capability bus with nothing registered. Records what the module registered.
final class RecordingCapabilityBus: CapabilityBus {
    private let ids = Mutex<[CapabilityID]>([])
    var registered: [CapabilityID] { ids.withLock { $0 } }
    func register<A: ModuleAction>(_ action: A.Type, handler: @escaping @Sendable (A.Input) async throws -> A.Output) async throws {
        ids.withLock { $0.append(A.id) }
    }
    func perform<A: ModuleAction>(_ action: A.Type, input: A.Input) async throws -> A.Output {
        throw CapabilityError.unavailable(A.id)
    }
}

/// Records posts; never fails.
final class RecordingNotifications: ModuleNotificationService {
    private let posts = Mutex<[ModuleNotification]>([])
    var posted: [ModuleNotification] { posts.withLock { $0 } }
    func post(_ notification: ModuleNotification) async throws -> String {
        try notification.validate()
        return posts.withLock { $0.append(notification); return "N\($0.count)" }
    }
}

/// Counts prompts, so a test can prove the module never asks on its own.
final class RecordingPermissions: ModulePermissionService {
    private let prompts = Mutex(0)
    var promptCount: Int { prompts.withLock { $0 } }
    func status(of permission: SystemPermission) async -> PermissionStatus { .notDetermined }
    func request(_ permission: SystemPermission) async throws -> PermissionStatus {
        prompts.withLock { $0 += 1 }
        return .granted
    }
}

/// One module's services, wired to the in-memory stand-ins above. Its temporary root goes when the test lets go of it.
final class TestServices {
    let root: URL
    let settings: MemorySettingsStorage
    let capabilities = RecordingCapabilityBus()
    let notifications = RecordingNotifications()
    let permissions = RecordingPermissions()

    init(settings: MemorySettingsStorage = MemorySettingsStorage()) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("template-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.settings = settings
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func context(id: ModuleID) -> ModuleContext {
        ModuleContext(
            moduleID: id,
            account: AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"),
            storage: ModuleStorage(rootURL: root),
            logger: ModuleLogger(subsystem: "tests", moduleID: id),
            settings: ModuleSettings(storage: settings),
            capabilities: capabilities,
            shell: ShellInteraction(setBadge: { _ in }, returnHome: {}),
            notifications: notifications,
            permissions: permissions
        )
    }
}

/// The smallest workspace a real `ModuleHost` can start modules in: every module enabled, each with its own temporary root.
final class TemporaryWorkspace: ModuleWorkspace {
    let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("template-workspace-\(UUID().uuidString)", isDirectory: true)
    let settings = MemorySettingsStorage()
    var sessions: any ModuleSessionStore { NoSessions() }

    /// The host lets go of the workspace once `stopAll()` has stopped its modules.
    deinit { try? FileManager.default.removeItem(at: root) }

    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { Set(descriptors.map(\.id)) }

    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL {
        let folder = root.appendingPathComponent(descriptor.id.rawValue, isDirectory: true).appendingPathComponent("data-v\(descriptor.storageSchemaVersion)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { settings }
    func setEnabled(_ enabled: Bool, for id: ModuleID) async throws {}
}

struct NoSessions: ModuleSessionStore {
    func openSessions() async throws -> [ModuleSessionRecord] { [] }
    func openOrReuse(for moduleID: ModuleID) async throws -> ModuleSessionRecord {
        ModuleSessionRecord(id: "session-1", moduleID: moduleID, activityTitle: nil, lastActiveAtMilliseconds: 0)
    }
    func close(_ sessionID: String) async throws {}
    func setActivityTitle(_ title: String?, for sessionID: String) async throws {}
}

/// Waits for a condition the host reaches asynchronously, giving up after 30 seconds of wall-clock time or when the test is
/// cancelled. Generous on purpose (ISA-47): under a full parallel `swift test` run the main actor is shared by many tests,
/// and a passing wait returns as soon as its condition holds.
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    while ContinuousClock.now < deadline, !Task.isCancelled {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return condition()
}
