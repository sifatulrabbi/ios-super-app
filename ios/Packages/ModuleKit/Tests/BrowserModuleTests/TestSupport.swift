import Foundation
import Synchronization
import ModuleKit
import ModuleHost
@testable import BrowserModule
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

// In-memory stand-ins for the shell, built only from public API (as the template's are), plus fakes for WebKit: a page,
// an engine, and a web view under the real `WebKitBrowserPage`.

final class MemorySettingsStorage: ModuleSettingsStorage {
    private let stored = Mutex<StoredModuleSettings?>(nil)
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

final class RecordingNotifications: ModuleNotificationService {
    private let count = Mutex(0)
    var posted: Int { count.withLock { $0 } }
    func post(_ notification: ModuleNotification) async throws -> String {
        count.withLock { $0 += 1; return "N\($0)" }
    }
}

final class RecordingPermissions: ModulePermissionService {
    private let prompts = Mutex(0)
    var promptCount: Int { prompts.withLock { $0 } }
    func status(of permission: SystemPermission) async -> PermissionStatus { .notDetermined }
    func request(_ permission: SystemPermission) async throws -> PermissionStatus {
        prompts.withLock { $0 += 1 }
        return .denied
    }
}

/// One module's services. Its temporary root goes when the test lets go of it.
final class TestServices {
    let root: URL
    let capabilities = RecordingCapabilityBus()
    let notifications = RecordingNotifications()
    let permissions = RecordingPermissions()

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("browser-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func context(workspaceID: String = BrowserStoreIDTests.workspaceA) -> ModuleContext {
        let id = BrowserModule.descriptor.id
        return ModuleContext(
            moduleID: id,
            account: AccountContext(workosUserID: "user_01", workspaceID: workspaceID),
            storage: ModuleStorage(rootURL: root),
            logger: ModuleLogger(subsystem: "tests", moduleID: id),
            settings: ModuleSettings(storage: MemorySettingsStorage()),
            capabilities: capabilities,
            shell: ShellInteraction(setBadge: { _ in }, returnHome: {}),
            notifications: notifications,
            permissions: permissions
        )
    }
}

/// The smallest workspace a real `ModuleHost` can start modules in.
final class TemporaryWorkspace: ModuleWorkspace {
    let account: AccountContext
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("browser-workspace-\(UUID().uuidString)", isDirectory: true)
    let settings = MemorySettingsStorage()
    var sessions: any ModuleSessionStore { NoSessions() }

    init(workspaceID: String = BrowserStoreIDTests.workspaceA) {
        account = AccountContext(workosUserID: "user_01", workspaceID: workspaceID)
    }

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

/// Waits for a condition the host reaches asynchronously, giving up after 30 seconds or when the test is cancelled.
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    while ContinuousClock.now < deadline, !Task.isCancelled {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return condition()
}

/// A page that records what it was asked to do. A test drives its events with `send(_:)`.
@MainActor final class FakeBrowserPage: BrowserPage {
    enum Call: Equatable {
        case load(URL), goBack, goForward, reload, stopLoading, pauseMedia, close
    }

    private(set) var calls: [Call] = []
    var state = BrowserPageState()
    var onEvent: ((BrowserPageEvent) -> Void)?
    private(set) var isClosed = false
    private let view = PlatformView()
    var hostView: PlatformView? { isClosed ? nil : view }

    func load(_ url: URL) { calls.append(.load(url)) }
    func goBack() { calls.append(.goBack) }
    func goForward() { calls.append(.goForward) }
    func reload() { calls.append(.reload) }
    func stopLoading() { calls.append(.stopLoading) }
    func pauseMedia() { calls.append(.pauseMedia) }
    func close() {
        calls.append(.close)
        isClosed = true
    }

    /// What WebKit would report: a new state goes into `state` first, as the real page reads it from its web view.
    func send(_ event: BrowserPageEvent) {
        if case let .stateChanged(newState) = event { state = newState }
        onEvent?(event)
    }
}

/// Makes fake pages, or throws when told to.
@MainActor final class FakeBrowserEngine: BrowserEngine {
    private(set) var pages: [FakeBrowserPage] = []
    private(set) var shutDownCount = 0
    var failMakingPages = false

    nonisolated init() {}

    func makePage() throws -> any BrowserPage {
        if failMakingPages || shutDownCount > 0 { throw BrowserEngineError.shutDown }
        let page = FakeBrowserPage()
        pages.append(page)
        return page
    }

    func shutDown() {
        shutDownCount += 1
        for page in pages where !page.isClosed { page.close() }
    }
}

/// A web view under the real `WebKitBrowserPage`, recording calls in order.
@MainActor final class FakeWebView: BrowserWebView {
    enum Call: Equatable {
        case open(URL), back, forward, reloadPage, stop, pauseMedia, clear, detach
    }

    private(set) var calls: [Call] = []
    var pageState = BrowserPageState()
    let view = PlatformView()

    func open(_ url: URL) { calls.append(.open(url)) }
    func back() { calls.append(.back) }
    func forward() { calls.append(.forward) }
    func reloadPage() { calls.append(.reloadPage) }
    func stop() { calls.append(.stop) }
    func pauseMedia() { calls.append(.pauseMedia) }
    func clear() { calls.append(.clear) }
    func detach() { calls.append(.detach) }
}
