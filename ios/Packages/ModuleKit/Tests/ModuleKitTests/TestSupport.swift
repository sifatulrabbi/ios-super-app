import Foundation
import SwiftUI
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// How a scripted module's `start()` behaves.
enum StartScript: Sendable {
    case succeed
    case fail
    /// Wait for the gate, then succeed. Honors cancellation.
    case waitFor(Gate)
    /// Wait for the gate even when cancelled, like a module that ignores cancellation.
    case ignoreCancellationUntil(Gate)
}

struct ScriptError: Error {}

/// Counts what the host did to each scripted module, across every instance it built.
final class ModuleLog: Sendable {
    private let state = Mutex<(made: [String: Int], stopped: [String: Int], contexts: [String: ModuleContext])>(([:], [:], [:]))
    func made(_ id: String) -> Int { state.withLock { $0.made[id, default: 0] } }
    func stopped(_ id: String) -> Int { state.withLock { $0.stopped[id, default: 0] } }
    func context(_ id: String) -> ModuleContext? { state.withLock { $0.contexts[id] } }
    fileprivate func recordMade(_ context: ModuleContext) { state.withLock { $0.made[context.moduleID.rawValue, default: 0] += 1; $0.contexts[context.moduleID.rawValue] = context } }
    fileprivate func recordStopped(_ id: String) { state.withLock { $0.stopped[id, default: 0] += 1 } }
}

final class ScriptedModule: ShellModule {
    private let id: String
    private let script: StartScript
    private let log: ModuleLog

    init(context: ModuleContext, script: StartScript, log: ModuleLog) {
        self.id = context.moduleID.rawValue
        self.script = script
        self.log = log
        log.recordMade(context)
    }

    func start() async throws {
        switch script {
        case .succeed: return
        case .fail: throw ScriptError()
        case .waitFor(let gate): try await gate.wait()
        case .ignoreCancellationUntil(let gate): await gate.waitIgnoringCancellation()
        }
    }

    func stop() async { log.recordStopped(id) }

    @MainActor func makeRootView() -> AnyView { AnyView(Text(id)) }
}

extension ModuleEntry {
    static func scripted(
        id: String,
        name: String,
        storageSchemaVersion: Int = 1,
        enabledByDefault: Bool = true,
        log: ModuleLog = ModuleLog(),
        script: @escaping @Sendable () -> StartScript = { .succeed }
    ) -> ModuleEntry {
        let descriptor = ModuleDescriptor(
            id: ModuleID(id), displayName: name, systemImage: "square", releaseVersion: "1.0.0",
            storageSchemaVersion: storageSchemaVersion, settingsSchemaVersion: 1, enabledByDefault: enabledByDefault
        )
        return ModuleEntry(descriptor: descriptor) { ScriptedModule(context: $0, script: script(), log: log) }
    }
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

    func waitIgnoringCancellation() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { s -> Bool in
                if s.open { return true }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// Like `waitIgnoringCancellation`, but polls so a cancelled task throws promptly.
    func wait() async throws {
        while !state.withLock({ $0.open }) {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// Stands in for `Task.sleep` so a test decides when the startup limit runs out.
final class ManualTimer: Sendable {
    private let state = Mutex<(requested: [Duration], waiters: [Int: CheckedContinuation<Void, Error>], next: Int)>(([], [:], 0))

    var requested: [Duration] { state.withLock { $0.requested } }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in try await self.wait(duration) }
    }

    /// Ends every sleep that is currently waiting.
    func fire() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Error>] in
            defer { s.waiters = [:] }
            return Array(s.waiters.values)
        }
        waiters.forEach { $0.resume() }
    }

    private func wait(_ duration: Duration) async throws {
        let key = state.withLock { s -> Int in s.requested.append(duration); s.next += 1; return s.next }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = state.withLock { s -> Bool in
                    if Task.isCancelled { return true }
                    s.waiters[key] = continuation
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: key) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

final class FakeWorkspace: ModuleWorkspace {
    let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    let root: URL
    private let state: Mutex<(enabled: Set<String>?, failingStorage: Set<String>, enabledReads: Int)>

    /// `enabled == nil` makes reading the enabled list fail.
    init(enabled: Set<String>?, failingStorage: Set<String> = []) {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("module-host-tests-\(UUID().uuidString)", isDirectory: true)
        state = Mutex((enabled, failingStorage, 0))
    }

    var enabledReads: Int { state.withLock { $0.enabledReads } }
    func setEnabled(_ enabled: Set<String>?) { state.withLock { $0.enabled = enabled } }

    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> {
        let enabled = state.withLock { s -> Set<String>? in s.enabledReads += 1; return s.enabled }
        guard let enabled else { throw ScriptError() }
        return Set(descriptors.map(\.id).filter { enabled.contains($0.rawValue) })
    }

    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL {
        if state.withLock({ $0.failingStorage.contains(descriptor.id.rawValue) }) { throw ScriptError() }
        return root.appendingPathComponent(descriptor.id.rawValue, isDirectory: true)
    }
}

/// Waits for a condition the host reaches asynchronously, failing after two seconds.
@MainActor func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<2_000 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    Issue.record("Condition never became true", sourceLocation: sourceLocation)
}
