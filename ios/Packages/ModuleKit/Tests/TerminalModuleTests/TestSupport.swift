import Foundation
import Synchronization
import ModuleKit
import ModuleHost
@testable import TerminalModule

let testEndpoint = TerminalEndpoint(url: URL(string: "ws://127.0.0.1:8436/v1/terminal")!, token: "test-token")
/// `testEndpoint`'s token as it is stored.
let testToken = TerminalToken(testEndpoint.token, for: testEndpoint.url)

/// One scripted connection. The test pushes frames in and reads what the app sent.
final class FakeConnection: TerminalConnection {
    private struct State {
        var sent: [TerminalFrame] = []
        var aliveChecks = 0
        var isClosed = false
    }

    private let state = Mutex(State())
    private let frames: AsyncThrowingStream<TerminalFrame, any Error>
    private let continuation: AsyncThrowingStream<TerminalFrame, any Error>.Continuation

    init() { (frames, continuation) = AsyncThrowingStream.makeStream() }

    var sent: [TerminalFrame] { state.withLock { $0.sent } }
    var sentTexts: [String] { sent.compactMap { if case .text(let text) = $0 { text } else { nil } } }
    var aliveChecks: Int { state.withLock { $0.aliveChecks } }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    func push(_ frame: TerminalFrame) { continuation.yield(frame) }
    func drop(_ reason: TerminalDisconnect) { continuation.finish(throwing: reason) }

    func receive() async throws -> TerminalFrame {
        for try await frame in frames { return frame }
        throw TerminalDisconnect.lost
    }
    func send(_ frame: TerminalFrame) { state.withLock { $0.sent.append(frame) } }
    func checkAlive() { state.withLock { $0.aliveChecks += 1 } }
    func close() {
        state.withLock { $0.isClosed = true }
        continuation.finish(throwing: TerminalDisconnect.lost)
    }
}

/// Answers each connect with the next scripted outcome, then with fresh connections.
final class FakeTransport: TerminalTransport {
    private struct State {
        var failures: [TerminalDisconnect]
        var endpoints: [TerminalEndpoint] = []
        var connections: [FakeConnection] = []
    }

    private let state: Mutex<State>
    init(failures: [TerminalDisconnect] = []) { state = Mutex(State(failures: failures)) }

    var endpoints: [TerminalEndpoint] { state.withLock { $0.endpoints } }
    var connections: [FakeConnection] { state.withLock { $0.connections } }

    func connect(to endpoint: TerminalEndpoint) async throws -> any TerminalConnection {
        try state.withLock { state in
            state.endpoints.append(endpoint)
            if !state.failures.isEmpty { throw state.failures.removeFirst() }
            let connection = FakeConnection()
            state.connections.append(connection)
            return connection
        }
    }
}

@MainActor final class FakeDisplay: TerminalDisplay {
    var onInput: (@MainActor (Data) -> Void)?
    var onResize: (@MainActor (TerminalSize) -> Void)?
    private(set) var output = Data()
    private(set) var resets = 0
    private(set) var isClosed = false

    nonisolated init() {}
    func feed(_ bytes: Data) { output.append(bytes) }
    func reset() { resets += 1 }
    func toggleKeyboard() {}
    func close() { isClosed = true }
}

final class MemoryTokenStore: TerminalTokenStore {
    struct Failure: Error {}
    private let token: Mutex<TerminalToken?>
    private let fails = Mutex(false)
    init(_ token: TerminalToken? = nil) { self.token = Mutex(token) }
    var current: TerminalToken? { token.withLock { $0 } }
    func setFails(_ value: Bool) { fails.withLock { $0 = value } }
    private func check() throws { if fails.withLock({ $0 }) { throw Failure() } }
    func load() throws -> TerminalToken? { try check(); return current }
    func save(_ token: TerminalToken) throws { try check(); self.token.withLock { $0 = token } }
    func delete() throws { try check(); token.withLock { $0 = nil } }
}

/// Answers `performJSON` from a script, and records what was asked.
final class ScriptedBus: CapabilityBus {
    private let calls = Mutex<[(id: String, input: String)]>([])
    private let script: @Sendable (CapabilityID, Data) async throws -> Data
    init(_ script: @escaping @Sendable (CapabilityID, Data) async throws -> Data = { id, _ in throw CapabilityError.unavailable(id) }) { self.script = script }

    var asked: [String] { calls.withLock { $0.map(\.id) } }
    var inputs: [String] { calls.withLock { $0.map(\.input) } }

    func register<A: ModuleAction>(_ action: A.Type, handler: @escaping @Sendable (A.Input) async throws -> A.Output) async throws {}
    func perform<A: ModuleAction>(_ action: A.Type, input: A.Input) async throws -> A.Output { throw CapabilityError.unavailable(A.id) }
    func performJSON(_ id: CapabilityID, input: Data) async throws -> Data {
        calls.withLock { $0.append((id.rawValue, String(decoding: input, as: UTF8.self))) }
        return try await script(id, input)
    }
}

final class MemorySettingsStorage: ModuleSettingsStorage {
    private let stored: Mutex<StoredModuleSettings?>
    init(_ initial: StoredModuleSettings? = nil) { stored = Mutex(initial) }
    var current: StoredModuleSettings? { stored.withLock { $0 } }
    func load() async throws -> StoredModuleSettings? { current }
    func save(_ settings: StoredModuleSettings) async throws { stored.withLock { $0 = settings } }
    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool {
        stored.withLock {
            guard $0 == expected else { return false }
            $0 = settings
            return true
        }
    }
}

/// Settings whose saves can be made to fail, as on a full disk.
final class FailingSettingsStorage: ModuleSettingsStorage {
    struct Failure: Error {}
    private let inner = MemorySettingsStorage()
    private let fails = Mutex(false)
    func setFails(_ value: Bool) { fails.withLock { $0 = value } }
    private func check() throws { if fails.withLock({ $0 }) { throw Failure() } }
    func load() async throws -> StoredModuleSettings? { try await inner.load() }
    func save(_ settings: StoredModuleSettings) async throws { try check(); try await inner.save(settings) }
    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool {
        try check()
        return try await inner.save(settings, replacing: expected)
    }
}

struct NoNotifications: ModuleNotificationService {
    func post(_ notification: ModuleNotification) async throws -> String { throw NotificationError.runClosed }
}

struct NoPermissions: ModulePermissionService {
    func status(of permission: SystemPermission) async -> PermissionStatus { .notDetermined }
    func request(_ permission: SystemPermission) async throws -> PermissionStatus { throw PermissionError.runClosed }
}

func testContext(settings: MemorySettingsStorage = MemorySettingsStorage(), capabilities: any CapabilityBus = ScriptedBus()) -> ModuleContext {
    ModuleContext(
        moduleID: TerminalModule.descriptor.id,
        account: AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"),
        storage: ModuleStorage(rootURL: FileManager.default.temporaryDirectory),
        logger: ModuleLogger(subsystem: "tests", moduleID: TerminalModule.descriptor.id),
        settings: ModuleSettings(storage: settings),
        capabilities: capabilities,
        shell: ShellInteraction(setBadge: { _ in }, returnHome: {}),
        notifications: NoNotifications(),
        permissions: NoPermissions()
    )
}

/// Waits for a condition reached asynchronously, for at most 30 seconds.
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    while ContinuousClock.now < deadline, !Task.isCancelled {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return condition()
}

func json(_ text: String) -> NSDictionary? {
    try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary
}

struct TerminalNoSessions: ModuleSessionStore {
    func openSessions() async throws -> [ModuleSessionRecord] { [] }
    func openOrReuse(for moduleID: ModuleID) async throws -> ModuleSessionRecord {
        ModuleSessionRecord(id: "session-1", moduleID: moduleID, activityTitle: nil, lastActiveAtMilliseconds: 0)
    }
    func close(_ sessionID: String) async throws {}
    func setActivityTitle(_ title: String?, for sessionID: String) async throws {}
}

/// The smallest workspace a real `ModuleHost` can start modules in: every module enabled, each with its own temporary root.
final class TerminalWorkspace: ModuleWorkspace {
    let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("terminal-workspace-\(UUID().uuidString)", isDirectory: true)
    let settings = MemorySettingsStorage()
    var sessions: any ModuleSessionStore { TerminalNoSessions() }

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
