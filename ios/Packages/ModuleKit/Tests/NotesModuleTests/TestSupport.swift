import Foundation
import Synchronization
import ModuleKit
import ModuleHost
@testable import NotesModule

// In-memory stand-ins for the shell, built only from public API (as the template's are), plus the in-memory
// `NotesRepository` the screen-model tests use.

/// The shell's `module_settings` row for one module, in memory.
final class MemorySettingsStorage: ModuleSettingsStorage {
    private let stored: Mutex<StoredModuleSettings?>
    init(_ initial: StoredModuleSettings? = nil) { stored = Mutex(initial) }
    /// What the row holds now, so a test can prove it was left untouched.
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

/// A settings row a test can hold mid-call or make fail: the next load or save waits inside until `release(_:)`, and
/// `failNextSave()` makes the next save throw without changing the row.
final class ControlledSettingsStorage: ModuleSettingsStorage {
    enum Call: Hashable { case load, save }
    struct SaveFailed: Error {}

    private struct State {
        var holds: [Call: @Sendable () -> Void] = [:]
        var waiting: [Call: [CheckedContinuation<Void, Never>]] = [:]
        var failNextSave = false
    }

    let base: MemorySettingsStorage
    private let state = Mutex(State())

    init(_ initial: StoredModuleSettings? = nil) { base = MemorySettingsStorage(initial) }

    var current: StoredModuleSettings? { base.current }

    /// The next call of this kind waits inside; `started` runs when it starts waiting.
    func hold(_ call: Call, started: @escaping @Sendable () -> Void = {}) {
        state.withLock { $0.holds[call] = started }
    }

    func release(_ call: Call) {
        let continuations = state.withLock { state in
            state.holds[call] = nil
            defer { state.waiting[call] = nil }
            return state.waiting[call] ?? []
        }
        for continuation in continuations { continuation.resume() }
    }

    func failNextSave() { state.withLock { $0.failNextSave = true } }

    private func waitIfHeld(_ call: Call) async {
        guard let started = state.withLock({ $0.holds.removeValue(forKey: call) }) else { return }
        await withCheckedContinuation { continuation in
            state.withLock { $0.waiting[call, default: []].append(continuation) }
            started()
        }
    }

    private func failIfAsked() throws {
        let fail = state.withLock { state in
            defer { state.failNextSave = false }
            return state.failNextSave
        }
        if fail { throw SaveFailed() }
    }

    func load() async throws -> StoredModuleSettings? {
        await waitIfHeld(.load)
        return try await base.load()
    }

    func save(_ settings: StoredModuleSettings) async throws {
        await waitIfHeld(.save)
        try failIfAsked()
        try await base.save(settings)
    }

    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool {
        await waitIfHeld(.save)
        try failIfAsked()
        return try await base.save(settings, replacing: expected)
    }
}

/// Notes' settings as a newer build saved them: a higher version and a field this build doesn't know. One copy for
/// every test of the checklist's "settings from a newer build".
let newerBuildNotesSettings = StoredModuleSettings(
    schemaVersion: NotesSettings.schemaVersion + 1,
    payload: Data(#"{"sortOrder":"title","showPreview":false,"pinnedFirst":true}"#.utf8)
)

final class NoCapabilities: CapabilityBus {
    func register<A: ModuleAction>(_ action: A.Type, handler: @escaping @Sendable (A.Input) async throws -> A.Output) async throws {}
    func perform<A: ModuleAction>(_ action: A.Type, input: A.Input) async throws -> A.Output { throw CapabilityError.unavailable(A.id) }
}

/// Records posts, so a test can prove Notes posts nothing.
final class RecordingNotifications: ModuleNotificationService {
    private let posts = Mutex(0)
    var postCount: Int { posts.withLock { $0 } }
    func post(_ notification: ModuleNotification) async throws -> String {
        posts.withLock { $0 += 1; return "N\($0)" }
    }
}

/// Counts prompts, so a test can prove Notes never asks.
final class RecordingPermissions: ModulePermissionService {
    private let prompts = Mutex(0)
    var promptCount: Int { prompts.withLock { $0 } }
    func status(of permission: SystemPermission) async -> PermissionStatus { .notDetermined }
    func request(_ permission: SystemPermission) async throws -> PermissionStatus {
        prompts.withLock { $0 += 1 }
        return .granted
    }
}

/// A fresh temporary folder, removed when the test lets go of it.
final class TemporaryFolder: Sendable {
    let url: URL
    init(_ label: String = "notes-tests") throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    var notesFile: URL { url.appendingPathComponent(NotesSchema.fileName) }
}

/// One module's services over a temporary storage root.
final class TestServices {
    let folder: TemporaryFolder
    let notifications = RecordingNotifications()
    let permissions = RecordingPermissions()
    /// The module's settings row. One `ModuleSettings` over it serves every context, as the shell's one per module does,
    /// so a value saved through one context reaches the `changes` streams of another.
    let settingsStorage: MemorySettingsStorage
    let settings: ModuleSettings
    var root: URL { folder.url }

    init(settings: MemorySettingsStorage = MemorySettingsStorage()) throws {
        folder = try TemporaryFolder()
        settingsStorage = settings
        self.settings = ModuleSettings(storage: settings)
    }

    func context(shell: ShellInteraction = ShellInteraction(setBadge: { _ in }, returnHome: {}), capabilities: any CapabilityBus = NoCapabilities()) -> ModuleContext {
        let id = NotesModule.descriptor.id
        return ModuleContext(
            moduleID: id,
            account: AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"),
            storage: ModuleStorage(rootURL: root),
            logger: ModuleLogger(subsystem: "tests", moduleID: id),
            settings: settings,
            capabilities: capabilities,
            shell: shell,
            notifications: notifications,
            permissions: permissions
        )
    }
}

/// A workspace for a real `ModuleHost`: every module enabled, storage at `<root>/modules/<id>/data-v<N>`, and a Clear
/// Data that does what the shell's does to the files: renames the module's folder out of use, then deletes it.
final class TestWorkspace: ModuleWorkspace {
    let account: AccountContext
    let root: URL
    let settings = MemorySettingsStorage()
    var sessions: any ModuleSessionStore { OneSession() }

    init(workspaceID: String = "01ARZ3NDEKTSV4RRFFQ69G5FAV", root: URL) {
        account = AccountContext(workosUserID: "user_\(workspaceID.suffix(4))", workspaceID: workspaceID)
        self.root = root
    }

    var modules: URL { root.appendingPathComponent("modules", isDirectory: true) }

    func folder(for descriptor: ModuleDescriptor) -> URL {
        modules.appendingPathComponent(descriptor.id.rawValue, isDirectory: true).appendingPathComponent("data-v\(descriptor.storageSchemaVersion)", isDirectory: true)
    }

    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { Set(descriptors.map(\.id)) }

    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL {
        let folder = folder(for: descriptor)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { settings }
    func setEnabled(_ enabled: Bool, for id: ModuleID) async throws {}

    func clearData(for descriptor: ModuleDescriptor) async throws {
        let folder = modules.appendingPathComponent(descriptor.id.rawValue, isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let clearing = modules.appendingPathComponent(".clearing-\(UUID().uuidString)-\(descriptor.id.rawValue)", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: clearing)
        try FileManager.default.removeItem(at: clearing)
    }
}

struct OneSession: ModuleSessionStore {
    func openSessions() async throws -> [ModuleSessionRecord] { [] }
    func openOrReuse(for moduleID: ModuleID) async throws -> ModuleSessionRecord {
        ModuleSessionRecord(id: "session-1", moduleID: moduleID, activityTitle: nil, lastActiveAtMilliseconds: 0)
    }
    func close(_ sessionID: String) async throws {}
    func setActivityTitle(_ title: String?, for sessionID: String) async throws {}
}

/// The in-memory `NotesRepository`. Records each write, so a test can see what reached "storage" and when, and can hold a
/// read, write or delete open (`hold(_:)`) to test what happens while one is under way.
actor InMemoryNotesRepository: NotesRepository {
    private enum State { case idle, open, closed }
    private var state = State.idle
    private var stored: [String: Note] = [:]
    private var clock: Int64 = 1_000
    private var counter = 0
    /// Every body written by `updateBody`, in order.
    private(set) var writes: [String] = []
    /// Kinds of call that wait inside (after their first checks) until `release(_:)`.
    enum Operation: Hashable { case read, write, delete }
    private var holds: [Operation: @Sendable () -> Void] = [:]
    private var held: [Operation: [CheckedContinuation<Void, Never>]] = [:]
    /// When set, `delete` throws after its hold.
    var deletesFail = false
    /// When set, `updateBody` throws after its hold, leaving the note as it was: a save that keeps failing.
    var writesFail = false

    init(notes: [Note] = []) {
        for note in notes { stored[note.id] = note }
    }

    func open() throws {
        if state == .closed { throw NotesRepositoryError.closed }
        state = .open
    }

    func close() { state = .closed }

    var isClosed: Bool { state == .closed }

    private func ready() throws {
        switch state {
        case .idle: throw NotesRepositoryError.notOpen
        case .closed: throw NotesRepositoryError.closed
        case .open: return
        }
    }

    private func tick() -> Int64 { clock += 1; return clock }

    /// The next call of this kind waits inside until `release(_:)`; `started` runs when it starts waiting. Later calls
    /// of that kind go straight through.
    func hold(_ operation: Operation, started: @escaping @Sendable () -> Void = {}) {
        holds[operation] = started
    }

    /// Lets the waiting call of this kind go on.
    func release(_ operation: Operation) {
        holds[operation] = nil
        for continuation in held[operation] ?? [] { continuation.resume() }
        held[operation] = nil
    }

    func setDeletesFail(_ fail: Bool) { deletesFail = fail }

    private func waitIfHeld(_ operation: Operation) async {
        guard let started = holds.removeValue(forKey: operation) else { return }
        started()
        await withCheckedContinuation { held[operation, default: []].append($0) }
    }

    /// Returns whatever matches when the read is answered, like a real store; a held read sees later changes.
    func list(sortedBy sort: NoteSort) async throws -> [Note] {
        try ready()
        await waitIfHeld(.read)
        try ready()
        return sort.apply(Array(stored.values))
    }

    func search(_ text: String, sortedBy sort: NoteSort) async throws -> [Note] {
        try ready()
        await waitIfHeld(.read)
        try ready()
        guard !NotesSearch.isBlankQuery(text) else { return sort.apply(Array(stored.values)) }
        return sort.apply(stored.values.filter { NotesSearch.matches($0.body, text) })
    }

    func note(id: String) async throws -> Note? {
        try ready()
        await waitIfHeld(.read)
        try ready()
        return stored[id]
    }

    func create(body: String) throws -> Note {
        try ready()
        if createsFail { throw CreateFailed() }
        counter += 1
        let stamp = tick()
        // Canonical-looking and increasing, like ULIDs.
        let id = "01J" + String(repeating: "0", count: 23 - String(counter).count) + String(counter)
        let note = Note(id: id, body: body, createdAtMilliseconds: stamp, updatedAtMilliseconds: stamp)
        stored[id] = note
        return note
    }

    func updateBody(id: String, to body: String) async throws -> Note {
        try ready()
        await waitIfHeld(.write)
        // Checked again after the hold: a write that resumes after `close()` must fail, as the SQLite actor's would.
        try ready()
        if writesFail { throw WriteFailed() }
        guard var note = stored[id] else { throw NotesRepositoryError.notFound }
        note.body = body
        note.updatedAtMilliseconds = tick()
        stored[id] = note
        writes.append(body)
        return note
    }

    /// Like SQLite's: the text and the last-change time stay.
    func setPinned(id: String, to pinned: Bool) throws -> Note {
        try ready()
        guard var note = stored[id] else { throw NotesRepositoryError.notFound }
        note.pinned = pinned
        stored[id] = note
        return note
    }

    struct DeleteFailed: Error {}
    struct WriteFailed: Error {}
    struct CreateFailed: Error {}

    func setWritesFail(_ fail: Bool) { writesFail = fail }

    /// When set, `create` throws a storage error (not `closed`), leaving nothing behind.
    private(set) var createsFail = false
    func setCreatesFail(_ fail: Bool) { createsFail = fail }

    /// Every stored note, last changed first, for tests that check what reached "storage".
    var all: [Note] { NoteSort.updated.apply(Array(stored.values)) }

    func delete(id: String) async throws {
        try ready()
        await waitIfHeld(.delete)
        if deletesFail { throw DeleteFailed() }
        stored[id] = nil
    }
}

/// The shell's side of `ShellInteraction`, in memory: it keeps the activity title and full screen the way the host does,
/// records every title call, and can leave full screen on its own (its handle) like the real shell.
@MainActor final class RecordingShell {
    /// Every `setActivityTitle` call, in order.
    private(set) var titleCalls: [String?] = []
    private(set) var fullScreenRequests: [Bool] = []
    /// The shell's state, which the module reads through `isFullScreen`.
    var isFullScreen = false

    var title: String? { titleCalls.last ?? nil }

    var interaction: ShellInteraction {
        ShellInteraction(
            setBadge: { _ in },
            returnHome: {},
            setActivityTitle: { [weak self] in self?.titleCalls.append($0) },
            requestFullScreen: { [weak self] on in
                self?.fullScreenRequests.append(on)
                self?.isFullScreen = on
            },
            isFullScreen: { [weak self] in self?.isFullScreen ?? false }
        )
    }
}

extension ShellInteraction {
    /// For tests that don't look at the shell: every call goes nowhere. Passed explicitly, since the model requires one.
    static var ignored: ShellInteraction { ShellInteraction(setBadge: { _ in }, returnHome: {}) }
}

extension ModuleSettings {
    /// A fresh, empty row in memory, so the model reads the defaults until something is saved.
    static var inMemory: ModuleSettings { ModuleSettings(storage: MemorySettingsStorage()) }

    /// Settings saved by a newer build, which this build refuses to read or replace.
    static var fromANewerBuild: ModuleSettings { ModuleSettings(storage: MemorySettingsStorage(newerBuildNotesSettings)) }
}

/// A debounce that waits until the test lets it go, so a test decides when "the wait ended". A wait whose task is
/// cancelled ends at once with `CancellationError`, as `Task.sleep` does, and is counted: `cancelledCount` is the event a
/// test waits for to know a pending save was called off, instead of sleeping and hoping.
final class ManualSleep: Sendable {
    private struct State {
        var lastID = 0
        /// Waits that `fire()` can end (or that were already called off). Counted in the same lock that stores the
        /// continuation, so a test that sees `sleepCount == n` and then fires really ends wait n (ISA-83: counting on entry
        /// let `fire()` run before the wait was stored, and the save never woke).
        var readyWaits = 0
        var cancelled = 0
        var waiting: [Int: CheckedContinuation<Void, any Error>] = [:]
        /// Cancelled before its continuation was stored.
        var cancelledEarly: Set<Int> = []
        /// Already ended by `fire()`; a later cancel of its task isn't a called-off wait.
        var fired: Set<Int> = []
    }

    private let state = Mutex(State())
    private let beforeWaiting: @Sendable () async -> Void

    /// `beforeWaiting` runs after a wait has begun and before it is stored, for `ManualSleepTests` to hold a wait in that
    /// gap. Other tests leave it empty.
    init(beforeWaiting: @escaping @Sendable () async -> Void = {}) {
        self.beforeWaiting = beforeWaiting
    }

    /// Waits that `fire()` can now end, plus waits that were called off before they were stored. A wait is counted only
    /// once it is stored (or has ended with `CancellationError`), so after `sleepCount` reaches n, `fire()` ends wait n.
    var sleepCount: Int { state.withLock { $0.readyWaits } }
    var cancelledCount: Int { state.withLock { $0.cancelled } }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] _ in
            let id = state.withLock { $0.lastID += 1; return $0.lastID }
            await beforeWaiting()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let early = state.withLock { state -> Bool in
                        state.readyWaits += 1
                        if state.cancelledEarly.remove(id) != nil { return true }
                        state.waiting[id] = continuation
                        return false
                    }
                    if early { continuation.resume(throwing: CancellationError()) }
                }
            } onCancel: {
                let continuation = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                    if state.fired.contains(id) { return nil }
                    state.cancelled += 1
                    if let continuation = state.waiting.removeValue(forKey: id) { return continuation }
                    state.cancelledEarly.insert(id)
                    return nil
                }
                continuation?.resume(throwing: CancellationError())
            }
        }
    }

    /// Ends every wait so far, as if the debounce ran out.
    func fire() {
        let continuations = state.withLock { state in
            defer { state.waiting = [:] }
            state.fired.formUnion(state.waiting.keys)
            return Array(state.waiting.values)
        }
        for continuation in continuations { continuation.resume() }
    }
}

/// Waits for a condition reached asynchronously, giving up after 30 seconds of wall-clock time or when the test is
/// cancelled (ISA-47: generous because a full parallel run shares the main actor).
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    while ContinuousClock.now < deadline, !Task.isCancelled {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return condition()
}

/// The async form, for conditions read from an actor.
@MainActor func eventuallyAsync(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    while ContinuousClock.now < deadline, !Task.isCancelled {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return await condition()
}
