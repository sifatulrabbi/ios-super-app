import Foundation
import Synchronization
import ModuleKit
@testable import iossuperapp

/// Stands in for the app being killed at one step, so a test can prove what the production code leaves on disk at every
/// point, not just at the points someone built by hand (ISA-36).
///
/// One counter covers both the file operations that go through `files` and the named `checkpoint`s (wire the code's
/// test hooks, such as `beforeClearingRows` or the migrator's `fault`, to `checkpoint`). So `killBefore: n` can land between
/// a successful rename and the database write after it. Steps `0..<n` run; step `n` and every step after it throw `Killed`
/// and have no effect, including the cleanup a catch block tries, exactly as nothing more happens after a real kill. With
/// `killBefore: nil` nothing is stopped, and `steps` records a clean run, whose count bounds an exhaustive sweep:
/// `for n in 0...clean.steps.count`.
///
/// Limits, which tests must respect:
/// - Reads keep telling the truth after the kill: `fileExists` and `contentsOfDirectory` still see the real disk, and the code
///   under test keeps running after `Killed` is thrown. So never assert on what the code returned or did after the kill;
///   "relaunch" with fresh objects on the same root and assert only on disk and database state.
/// - A step is all or nothing. A partly copied folder or a half-removed tree is not modeled; keep the hand-built tests for those.
/// - Only steps that go through `files`, `checkpoint`, `KillAwareMigrationJournal`, or `KillAwarePINCredentials` count. A
///   direct `FileManager` call or a database write that isn't behind a checkpoint still happens after the kill.
/// - One sweep drives one call path at a time. The counter is safe across threads and nothing slips through after the
///   trip, but with concurrent callers which step gets number `n` depends on scheduling, so a kill point isn't repeatable.
/// - A negative `killBefore` acts like 0: no step happens.
final class CrashingFileOps: Sendable {
    struct Killed: Error, Equatable {}

    /// The first step that doesn't happen; nil never stops anything.
    let killBefore: Int?

    private struct State {
        var ran: [FileStep] = []
        var blocked: [FileStep] = []
    }
    private let state = Mutex(State())

    init(killBefore: Int? = nil) {
        self.killBefore = killBefore
    }

    /// File operations that count on this double's step counter.
    var files: FileOps {
        FileOps(beforeStep: { [self] step in try enter(step) })
    }

    /// A named point between two steps. Throws `Killed` from the kill point on.
    func checkpoint(_ label: String) throws {
        try enter(.checkpoint(label))
    }

    /// The steps let through, in order. A step that was let through can still fail on its own (for example, removing a
    /// file that isn't there); it is counted all the same.
    var steps: [FileStep] { state.withLock { $0.ran } }

    /// The steps attempted from the kill point on, none of which had any effect.
    var blocked: [FileStep] { state.withLock { $0.blocked } }

    var tripped: Bool { !blocked.isEmpty }

    private func enter(_ step: FileStep) throws {
        let killed = state.withLock { state in
            if let killBefore, state.ran.count >= killBefore {
                state.blocked.append(step)
                return true
            }
            state.ran.append(step)
            return false
        }
        if killed { throw Killed() }
    }
}

/// A migration journal that dies with the app: each write is a step on the same counter as the file operations, so after
/// the kill no write lands. The migrator's catch block then can't record `failed`, and the `started` row stays, as after a
/// real kill. Reads pass through and tell the truth, like `fileExists` on `CrashingFileOps`.
///
/// `ModuleDataMigrator` already takes its journal through `ModuleMigrationJournal`, so this fake needs no production change.
/// It implements only the protocol's requirements; the `update(id:to:errorCode:)` convenience in the protocol's extension
/// forwards to `update(id:to:errorCode:launch:)`, so its writes count here too.
///
/// Never wrap `ShellModuleMigrationJournal` in this with the same `CrashingFileOps`: that journal already checkpoints its own
/// writes through the workspace's `files`, under the same labels, so each write would count twice.
nonisolated struct KillAwareMigrationJournal: ModuleMigrationJournal {
    let base: any ModuleMigrationJournal
    let crash: CrashingFileOps

    func rows(for moduleID: ModuleID) throws -> [ModuleMigrationRow] {
        try base.rows(for: moduleID)
    }

    func insertStarted(id: String, moduleID: ModuleID, from: Int, to: Int) throws {
        try crash.checkpoint("journal.insertStarted")
        try base.insertStarted(id: id, moduleID: moduleID, from: from, to: to)
    }

    func update(id: String, to state: ModuleMigrationRow.State, errorCode: String?, launch: String?) throws {
        try crash.checkpoint("journal.update.\(state.rawValue)")
        try base.update(id: id, to: state, errorCode: errorCode, launch: launch)
    }

    func markConfirmed(id: String, launch: String) throws {
        try crash.checkpoint("journal.markConfirmed")
        try base.markConfirmed(id: id, launch: launch)
    }
}

/// A PIN credential store that dies with the app: each Keychain write or delete is a step on the same counter as the file
/// operations, so after the kill no verifier is added, replaced, or removed. Reads pass through and tell the truth. The
/// wrapped store outlives the "relaunch", as the Keychain outlives the process: hand `base` to the next service.
///
/// `LocalAccountSetupService` already takes its store through `PINCredentialStoring`, so this fake needs no production change.
nonisolated struct KillAwarePINCredentials: PINCredentialStoring {
    let base: any PINCredentialStoring
    let crash: CrashingFileOps

    func load(workspaceID: String) throws -> PINCredential? {
        try base.load(workspaceID: workspaceID)
    }

    func add(_ credential: PINCredential) throws {
        try crash.checkpoint("pin.add")
        try base.add(credential)
    }

    func replace(_ credential: PINCredential) throws {
        try crash.checkpoint("pin.replace")
        try base.replace(credential)
    }

    func remove(workspaceID: String) throws {
        try crash.checkpoint("pin.remove")
        try base.remove(workspaceID: workspaceID)
    }
}

/// An in-memory `module_migrations` table with the same rules as `ShellModuleMigrationJournal`, for tests that don't need a
/// workspace: the migration ID is unique (the primary key), rows come back ordered by start time and then ID, and updates
/// follow the same SQL. It outlives a "relaunch": hand the same instance to the next migrator.
///
/// It can't model Clear Data's raw-SQL update that marks every module row `failed/cleared`; tests that mix Clear and
/// migrations use the SQL journal.
final class MemoryMigrationJournal: ModuleMigrationJournal {
    struct DuplicateMigrationID: Error, Equatable { let id: String }

    struct Entry: Equatable {
        var moduleID: String
        var row: ModuleMigrationRow
        var errorCode: String?
        var startedAtMilliseconds: Int64
    }
    private let entries = Mutex<[Entry]>([])
    private let nowMilliseconds: @Sendable () -> Int64

    /// Without a clock, each insert starts one millisecond after the last, so insertion order is the SQL order.
    init(nowMilliseconds: (@Sendable () -> Int64)? = nil) {
        if let nowMilliseconds {
            self.nowMilliseconds = nowMilliseconds
        } else {
            let ticks = Ticks()
            self.nowMilliseconds = { ticks.next() }
        }
    }

    private final class Ticks: Sendable {
        private let value = Mutex<Int64>(0)
        func next() -> Int64 { value.withLock { $0 += 1; return $0 } }
    }

    /// Every row, in `ORDER BY started_at_ms, migration_id` order.
    var all: [Entry] {
        entries.withLock { entries in
            entries.sorted { ($0.startedAtMilliseconds, $0.row.id) < ($1.startedAtMilliseconds, $1.row.id) }
        }
    }

    func rows(for moduleID: ModuleID) throws -> [ModuleMigrationRow] {
        all.filter { $0.moduleID == moduleID.rawValue }.map(\.row)
    }

    func insertStarted(id: String, moduleID: ModuleID, from: Int, to: Int) throws {
        let now = nowMilliseconds()
        try entries.withLock { entries in
            guard !entries.contains(where: { $0.row.id == id }) else { throw DuplicateMigrationID(id: id) }
            entries.append(Entry(moduleID: moduleID.rawValue, row: ModuleMigrationRow(id: id, fromVersion: from, toVersion: to, state: .started, switchedLaunch: nil, confirmedLaunch: nil), errorCode: nil, startedAtMilliseconds: now))
        }
    }

    func update(id: String, to state: ModuleMigrationRow.State, errorCode: String?, launch: String?) throws {
        entries.withLock { entries in
            for index in entries.indices where entries[index].row.id == id {
                let row = entries[index].row
                entries[index].row = ModuleMigrationRow(id: row.id, fromVersion: row.fromVersion, toVersion: row.toVersion, state: state, switchedLaunch: launch ?? row.switchedLaunch, confirmedLaunch: row.confirmedLaunch)
                entries[index].errorCode = errorCode
            }
        }
    }

    func markConfirmed(id: String, launch: String) throws {
        entries.withLock { entries in
            for index in entries.indices where entries[index].row.id == id && entries[index].row.confirmedLaunch == nil {
                let row = entries[index].row
                entries[index].row = ModuleMigrationRow(id: row.id, fromVersion: row.fromVersion, toVersion: row.toVersion, state: row.state, switchedLaunch: row.switchedLaunch, confirmedLaunch: launch)
            }
        }
    }
}
