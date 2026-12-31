import CoreGraphics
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

    func context(
        workspaceID: String = BrowserStoreIDTests.workspaceA,
        shell: ShellInteraction = ShellInteraction(setBadge: { _ in }, returnHome: {}),
        capabilities: (any CapabilityBus)? = nil,
        settings: ModuleSettings? = nil
    ) -> ModuleContext {
        let id = BrowserModule.descriptor.id
        return ModuleContext(
            moduleID: id,
            account: AccountContext(workosUserID: "user_01", workspaceID: workspaceID),
            storage: ModuleStorage(rootURL: root),
            logger: ModuleLogger(subsystem: "tests", moduleID: id),
            settings: settings ?? ModuleSettings(storage: MemorySettingsStorage()),
            capabilities: capabilities ?? self.capabilities,
            shell: shell,
            notifications: notifications,
            permissions: permissions
        )
    }
}

/// A folder of its own for one test, removed when the test lets go of it.
final class TemporaryFolder: Sendable {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("browser-tabs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    var tabsFile: URL { url.appendingPathComponent(BrowserSchema.fileName) }
}

/// A one-shot latch that tests open by hand.
final class Gate: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func open() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            defer { s.waiters = [] }
            return s.waiters
        }
        waiters.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { s -> Bool in
                if s.open { return true }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

/// The tabs in memory, with the repository's errors, a record of every save in order, and switches to make calls fail
/// or hold a save until a test lets it go.
final class InMemoryBrowserTabRepository: BrowserTabRepository {
    private struct State {
        var isOpen = false
        var isClosed = false
        var stored = SavedTabs.empty
        var saves: [SavedTabs] = []
        var loads = 0
        var failNextSave = false
        var failLoads = false
        var failOpen = false
        var holdNextSave: Gate?
        var holdNextLoad: Gate?
        var savesStarted = 0
        var loadsStarted = 0
        var closes = 0
    }

    private let state = Mutex(State())

    init(_ stored: SavedTabs = .empty) {
        state.withLock { $0.stored = stored }
    }

    struct Failure: Error {}

    var stored: SavedTabs { state.withLock { $0.stored } }
    var saves: [SavedTabs] { state.withLock { $0.saves } }
    var loads: Int { state.withLock { $0.loads } }
    var savesStarted: Int { state.withLock { $0.savesStarted } }
    var isOpen: Bool { state.withLock { $0.isOpen } }
    var isClosed: Bool { state.withLock { $0.isClosed } }
    var closes: Int { state.withLock { $0.closes } }
    func failNextSave() { state.withLock { $0.failNextSave = true } }
    func failLoads() { state.withLock { $0.failLoads = true } }
    func failOpen() { state.withLock { $0.failOpen = true } }
    var loadsStarted: Int { state.withLock { $0.loadsStarted } }
    /// The next save waits for `gate` before it stores anything.
    func holdNextSave(until gate: Gate) { state.withLock { $0.holdNextSave = gate } }
    /// The next load waits for `gate` before it reads anything.
    func holdNextLoad(until gate: Gate) { state.withLock { $0.holdNextLoad = gate } }

    func open() async throws {
        try state.withLock { s in
            if s.isClosed { throw BrowserTabRepositoryError.closed }
            if s.failOpen { throw BrowserTabRepositoryError.unsupportedSchema(found: 9) }
            s.isOpen = true
        }
    }

    func close() async {
        state.withLock { s in
            s.isClosed = true
            s.closes += 1
        }
    }

    private func check() throws {
        try state.withLock { s in
            if s.isClosed { throw BrowserTabRepositoryError.closed }
            if !s.isOpen { throw BrowserTabRepositoryError.notOpen }
        }
    }

    func load() async throws -> SavedTabs {
        try check()
        let gate = state.withLock { s in
            s.loadsStarted += 1
            defer { s.holdNextLoad = nil }
            return s.holdNextLoad
        }
        await gate?.wait()
        return try state.withLock { s in
            s.loads += 1
            if s.failLoads { throw Failure() }
            return s.stored
        }
    }

    func save(_ tabs: SavedTabs) async throws {
        try check()
        let gate = state.withLock { s in
            s.savesStarted += 1
            defer { s.holdNextSave = nil }
            return s.holdNextSave
        }
        await gate?.wait()
        try check()
        try state.withLock { s in
            if s.failNextSave {
                s.failNextSave = false
                throw Failure()
            }
            s.stored = tabs
            s.saves.append(tabs)
        }
    }
}

/// Recents titles a model set, in order.
@MainActor final class TitleRecorder {
    private(set) var titles: [String?] = []
    var shell: ShellInteraction {
        ShellInteraction(setBadge: { _ in }, returnHome: {}, setActivityTitle: { [weak self] title in self?.titles.append(title) })
    }
}

/// An open in-memory repository holding `stored`.
func openRepository(_ stored: SavedTabs = .empty) async throws -> InMemoryBrowserTabRepository {
    let repository = InMemoryBrowserTabRepository(stored)
    try await repository.open()
    return repository
}

/// A screen model that has loaded what `repository` holds (an empty, open one when not given).
@MainActor func loadedModel(
    engine: (any BrowserEngine)?,
    repository: InMemoryBrowserTabRepository? = nil,
    writer: BrowserTabWriter? = nil,
    shell: ShellInteraction = ShellInteraction(setBadge: { _ in }, returnHome: {}),
    liveLimit: Int = BrowserScreenModel.defaultLiveLimit,
    tabLimit: Int = BrowserScreenModel.defaultTabLimit
) async -> BrowserScreenModel {
    let repository = if let repository { repository } else { try! await openRepository() }
    let model = BrowserScreenModel(engine: engine, writer: writer ?? BrowserTabWriter(repository: repository), shell: shell, liveLimit: liveLimit, tabLimit: tabLimit)
    await model.load()
    return model
}

/// Opens `url` from the selected tab's field, the way the user does; from the home screen this shows the page. A fresh
/// tab is at home, and only a search (or forward) leaves it, so a test sending page events to a fresh tab searches first.
@MainActor func search(_ model: BrowserScreenModel, for url: URL) {
    model.addressDraft = url.absoluteString
    model.submitAddress()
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
        case load(URL), goBack, goForward, reload, stopLoading, pauseMedia, close, restore(String)
    }

    private(set) var calls: [Call] = []
    var state = BrowserPageState()
    var onEvent: ((BrowserPageEvent) -> Void)?
    private(set) var isClosed = false
    private let view = PlatformView()
    var hostView: PlatformView? { isClosed ? nil : view }
    /// Every load and Back finishes at once, with a history, as a fast site would; otherwise a test sends the events.
    var loadsAtOnce = false
    private var visited: [URL] = []
    var hasHistory = false
    /// What `isOnScreen` answers the first times it is asked, before the value it was set to.
    var firstLooks: [Bool] = []
    private var isShown = true
    var isOnScreen: Bool {
        get { firstLooks.isEmpty ? isShown : firstLooks.removeFirst() }
        set { isShown = newValue }
    }
    private(set) var scripts: [(body: String, arguments: [String: Any])] = []
    /// What a script answers with; by default nothing readable.
    var onScript: (String) async throws -> String = { _ in "" }
    var onSnapshot: () async throws -> CGImage = { throw BrowserPageError.noAnswer }

    func load(_ url: URL) {
        calls.append(.load(url))
        guard loadsAtOnce else { return }
        visited.append(url)
        arrive()
    }
    func goBack() {
        calls.append(.goBack)
        guard loadsAtOnce, visited.count > 1 else { return }
        visited.removeLast()
        arrive()
    }
    /// A navigation to the last visited address, done.
    func arrive() {
        guard let url = visited.last else { return }
        send(.started)
        send(.stateChanged(BrowserPageState(url: url, title: "Title of \(url.lastPathComponent)", canGoBack: visited.count > 1)))
    }
    func runScript(_ body: String, arguments: [String: Any]) async throws -> String {
        scripts.append((body, arguments))
        return try await onScript(body)
    }
    func snapshot() async throws -> CGImage { try await onSnapshot() }
    func goForward() { calls.append(.goForward) }
    func reload() { calls.append(.reload) }
    func stopLoading() { calls.append(.stopLoading) }
    func pauseMedia() { calls.append(.pauseMedia) }
    /// "history of <address>" while open and showing an address, so a test can see which page's history came back.
    func history() -> BrowserHistory? {
        guard !isClosed, let url = state.url else { return nil }
        return BrowserHistory(value: "history of \(url.absoluteString)")
    }
    func restore(_ history: BrowserHistory) { calls.append(.restore(history.value as? String ?? "?")) }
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
    /// How many pages were still open when `shutDown()` was first called.
    private(set) var pagesOpenAtShutDown: Int?
    /// The most pages open at the same moment, counted as each page is made.
    private(set) var mostOpenAtOnce = 0
    var failMakingPages = false
    /// Prepares each page as it is made, before its tab uses it.
    var onMake: (FakeBrowserPage) -> Void = { _ in }

    nonisolated init() {}

    func makePage() throws -> any BrowserPage {
        if failMakingPages || shutDownCount > 0 { throw BrowserEngineError.shutDown }
        let page = FakeBrowserPage()
        onMake(page)
        pages.append(page)
        mostOpenAtOnce = max(mostOpenAtOnce, pages.filter { !$0.isClosed }.count)
        return page
    }

    func shutDown() {
        if pagesOpenAtShutDown == nil { pagesOpenAtShutDown = pages.filter { !$0.isClosed }.count }
        shutDownCount += 1
        for page in pages where !page.isClosed { page.close() }
    }
}

/// A web view under the real `WebKitBrowserPage`, recording calls in order.
@MainActor final class FakeWebView: BrowserWebView {
    enum Call: Equatable {
        case open(URL), back, forward, reloadPage, stop, pauseMedia, closeMediaPresentations, clear, detach
    }

    private(set) var calls: [Call] = []
    var pageState = BrowserPageState()
    let view = PlatformView()
    var interactionState: Any?

    func open(_ url: URL) { calls.append(.open(url)) }
    func back() { calls.append(.back) }
    func forward() { calls.append(.forward) }
    func reloadPage() { calls.append(.reloadPage) }
    func stop() { calls.append(.stop) }
    func pauseMedia() { calls.append(.pauseMedia) }
    func closeMediaPresentations() { calls.append(.closeMediaPresentations) }
    func clear() { calls.append(.clear) }
    func detach() { calls.append(.detach) }
    var hasHistory = false
    var isOnScreen = true
    var scriptAnswer: Result<String, any Error> = .success("")
    private(set) var scripts: [(body: String, arguments: [String: Any])] = []
    func runScript(_ body: String, arguments: [String: Any], completion: @escaping @MainActor (Result<String, any Error>) -> Void) {
        scripts.append((body, arguments))
        completion(scriptAnswer)
    }
    func snapshot(completion: @escaping @MainActor (Result<CGImage, any Error>) -> Void) { completion(.failure(BrowserPageError.noAnswer)) }
}

/// Stands in for the app's audio session: counts each setup, and fails each when told to.
final class AudioSessionSpy: Sendable {
    struct SetUpFailed: Error {}
    private let calls = Mutex(0)
    private let failing: Bool
    var count: Int { calls.withLock { $0 } }

    init(failing: Bool = false) { self.failing = failing }

    @Sendable func setUp() throws {
        calls.withLock { $0 += 1 }
        if failing { throw SetUpFailed() }
    }
}
