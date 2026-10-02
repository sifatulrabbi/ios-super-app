import Foundation
import GRDB
import ModuleKit
import ModuleHost

/// One row of the `module_migrations` journal. It is only a hint: what is on disk decides what is active.
nonisolated struct ModuleMigrationRow: Equatable, Sendable {
    enum State: String, Sendable { case started, switched, completed, failed }
    let id: String
    let fromVersion: Int
    let toVersion: Int
    let state: State
    /// The app launch that switched to the migrated copy.
    let switchedLaunch: String?
    /// The app launch that went to the background normally with the module running on the migrated copy.
    /// The old copy goes only after a start in a launch after this one.
    let confirmedLaunch: String?
}

nonisolated protocol ModuleMigrationJournal: Sendable {
    func rows(for moduleID: ModuleID) throws -> [ModuleMigrationRow]
    func insertStarted(id: String, moduleID: ModuleID, from: Int, to: Int) throws
    func update(id: String, to state: ModuleMigrationRow.State, errorCode: String?, launch: String?) throws
    func markConfirmed(id: String, launch: String) throws
}

nonisolated extension ModuleMigrationJournal {
    func update(id: String, to state: ModuleMigrationRow.State, errorCode: String?) throws {
        try update(id: id, to: state, errorCode: errorCode, launch: nil)
    }
}

/// Identifies this app launch for the migration journal.
nonisolated enum AppLaunch {
    static let id = UUID().uuidString
}

/// Brings one module's private data in one account's workspace up to the current schema, following the ISA-8 decision table.
///
/// The original `data-vK` is never changed: steps run on a copy in `.migrating-<id>/`, the copy is validated, renamed into
/// `data-vN` (a rename within one folder is atomic), and `data-vK` is removed only after the module has started on `data-vN`.
/// After a crash, the folders on disk decide what is active; the journal only says which pair of folders belongs together.
nonisolated struct ModuleDataMigrator {
    enum Step: Sendable { case afterStartedRow, afterCopy, afterSteps, afterValidate, afterRename }

    let moduleFolder: URL
    let moduleID: ModuleID
    let currentVersion: Int
    let migration: ModuleStorageMigration?
    let journal: any ModuleMigrationJournal
    let makeID: @Sendable () throws -> String
    let launchID: String
    /// The file operations the migration's folder steps use; a test passes one that stops the app at any step (ISA-36).
    var files: FileOps = .live
    /// Runs at each step. Tests throw from it to stand in for a failure there; `afterRename` throws past the journal update,
    /// leaving the disk exactly as a kill right after the rename would.
    var fault: @Sendable (Step) throws -> Void = { _ in }

    private func folder(_ version: Int) -> URL { moduleFolder.appendingPathComponent("data-v\(version)", isDirectory: true) }

    /// The current `data-vN`, migrating into it first when needed.
    func prepare() async throws -> URL {
        try files.createDirectory(at: moduleFolder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        // A temp folder is never the active copy (the rename into data-vN is atomic), so leftovers are always safe to remove.
        for name in try files.contentsOfDirectory(atPath: moduleFolder.path) where name.hasPrefix(".migrating-") {
            try files.removeItem(at: moduleFolder.appendingPathComponent(name))
        }
        for row in try journal.rows(for: moduleID) {
            if row.state == .started && !files.fileExists(atPath: folder(row.toVersion).path) {
                try journal.update(id: row.id, to: .failed, errorCode: "interrupted")
            } else if row.state == .switched && row.toVersion != currentVersion {
                // From another build's migration (for example a newer one, before a downgrade). It must never drive cleanup here.
                try journal.update(id: row.id, to: .failed, errorCode: "stale")
            }
        }
        let rows = try journal.rows(for: moduleID)

        let names = try files.contentsOfDirectory(atPath: moduleFolder.path).filter { $0.wholeMatch(of: /data-v[0-9]+/) != nil }
        // Only canonical names count; a name like data-v01 is unknown data and must not be guessed at.
        let versions = Set(names.compactMap { name in Int(name.dropFirst("data-v".count)).flatMap { "data-v\($0)" == name ? $0 : nil } })
        guard versions.count == names.count else { throw Self.unsupported("Found \(names.sorted().joined(separator: ", "))") }
        let n = currentVersion

        switch versions.count {
        case 0:
            try files.createDirectory(at: folder(n), withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            return folder(n)
        case 1 where versions.contains(n):
            for row in rows where row.state == .switched && !files.fileExists(atPath: folder(row.fromVersion).path) {
                try journal.update(id: row.id, to: .completed, errorCode: nil)
            }
            return folder(n)
        case 1:
            let k = versions.first!
            guard k < n else { throw Self.unsupported("Found data-v\(k), newer than this build's data-v\(n)") }
            guard let migration else { throw Self.unsupported("Found data-v\(k); this module has no migration to data-v\(n)") }
            guard k >= migration.oldestSupportedVersion else { throw Self.unsupported("Found data-v\(k), older than the oldest supported data-v\(migration.oldestSupportedVersion)") }
            return try await migrate(from: k, using: migration)
        case 2 where versions.contains(n):
            let k = versions.subtracting([n]).first!
            // Both folders: the rename finished. If the journal pairs them, data-vN is active and data-vK waits for cleanup.
            // A `completed` pair means a power loss came between recording completion and removing data-vK: still paired.
            guard let row = rows.last(where: { [.started, .switched, .completed].contains($0.state) && $0.fromVersion == k && $0.toVersion == n }) else {
                throw Self.unsupported("Found data-v\(k) beside data-v\(n) with no migration that explains them")
            }
            if row.state == .started { try journal.update(id: row.id, to: .switched, errorCode: nil, launch: launchID) }
            if row.state == .completed { try journal.update(id: row.id, to: .switched, errorCode: nil, launch: row.switchedLaunch) }
            return folder(n)
        default:
            throw Self.unsupported("Found \(names.sorted().joined(separator: ", "))")
        }
    }

    /// The app went to the background normally while the module was running on `data-vN`: the migrated copy has been used
    /// for real. A crash loop or a kill never gets here, so it never confirms.
    func confirm() throws {
        for row in try journal.rows(for: moduleID) where row.state == .switched && row.confirmedLaunch == nil && belongsToThisBuild(row) {
            try journal.markConfirmed(id: row.id, launch: launchID)
        }
    }

    /// After the module has started on `data-vN`: remove the old copy a confirmed migration left, and complete its row.
    /// Only in a launch after the confirmation; a start returning says little about the data, and the old copy is the only other one.
    func finishAfterStart() throws {
        for row in try journal.rows(for: moduleID) where row.state == .switched && belongsToThisBuild(row) {
            guard let confirmed = row.confirmedLaunch, confirmed != launchID else { continue }
            let old = folder(row.fromVersion)
            if files.fileExists(atPath: old.path) { try files.removeItem(at: old) }
            try journal.update(id: row.id, to: .completed, errorCode: nil)
        }
    }

    /// Only a row that names this build's folder, which exists, and an old folder that isn't it.
    private func belongsToThisBuild(_ row: ModuleMigrationRow) -> Bool {
        row.toVersion == currentVersion && row.fromVersion != currentVersion && files.fileExists(atPath: folder(currentVersion).path)
    }

    private func migrate(from k: Int, using migration: ModuleStorageMigration) async throws -> URL {
        let id = try makeID()
        try journal.insertStarted(id: id, moduleID: moduleID, from: k, to: currentVersion)
        let temp = moduleFolder.appendingPathComponent(".migrating-\(id)", isDirectory: true)
        let work = temp.appendingPathComponent("data", isDirectory: true)
        do {
            try fault(.afterStartedRow)
            try files.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
            try Task.checkCancellation()
            // The whole folder, including any -wal and -shm files of the module's own databases.
            try files.copyItem(at: folder(k), to: work)
            try fault(.afterCopy)
            for version in k..<currentVersion {
                try Task.checkCancellation()
                try await migration.migrate(version, work)
            }
            try fault(.afterSteps)
            try await migration.validate(work)
            try Task.checkCancellation()
            try fault(.afterValidate)
            try files.moveItem(at: work, to: folder(currentVersion))
        } catch {
            try? files.removeItem(at: temp)
            try? journal.update(id: id, to: .failed, errorCode: error is CancellationError ? "cancelled" : "step_failed")
            if error is CancellationError { throw error }
            throw ModuleFailure(.storageMigrationFailed, message: "Migrating data-v\(k) to data-v\(currentVersion) failed (\(type(of: error)))")
        }
        try? files.removeItem(at: temp)
        try fault(.afterRename)
        try journal.update(id: id, to: .switched, errorCode: nil, launch: launchID)
        return folder(currentVersion)
    }

    private static func unsupported(_ message: String) -> ModuleFailure {
        ModuleFailure(.storageUnsupported, message: "\(message). Nothing was deleted.")
    }
}

/// The account's `module_migrations` table.
nonisolated struct ShellModuleMigrationJournal: ModuleMigrationJournal {
    let open: @Sendable () throws -> DatabaseQueue
    let nowMilliseconds: @Sendable () -> Int64
    /// The workspace's file operations: each write below is a step on them, so a test can stop the app before it (ISA-36).
    let files: FileOps

    func rows(for moduleID: ModuleID) throws -> [ModuleMigrationRow] {
        try open().read { db in
            try Row.fetchAll(db, sql: "SELECT migration_id, from_schema, to_schema, state, switched_launch, confirmed_launch FROM module_migrations WHERE module_id = ? ORDER BY started_at_ms, migration_id", arguments: [moduleID.rawValue]).map {
                ModuleMigrationRow(id: $0["migration_id"], fromVersion: $0["from_schema"], toVersion: $0["to_schema"], state: ModuleMigrationRow.State(rawValue: $0["state"]) ?? .failed, switchedLaunch: $0["switched_launch"], confirmedLaunch: $0["confirmed_launch"])
            }
        }
    }

    func insertStarted(id: String, moduleID: ModuleID, from: Int, to: Int) throws {
        let now = nowMilliseconds()
        try files.checkpoint("journal.insertStarted")
        try open().write { db in
            try db.execute(sql: "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES (?, ?, ?, ?, 'started', ?)", arguments: [id, moduleID.rawValue, from, to, now])
        }
    }

    func update(id: String, to state: ModuleMigrationRow.State, errorCode: String?, launch: String?) throws {
        let now = nowMilliseconds()
        let finished: Int64? = (state == .completed || state == .failed) ? now : nil
        try files.checkpoint("journal.update.\(state.rawValue)")
        try open().write { db in
            try db.execute(sql: "UPDATE module_migrations SET state = ?, error_code = ?, finished_at_ms = COALESCE(?, finished_at_ms), switched_launch = COALESCE(?, switched_launch) WHERE migration_id = ?", arguments: [state.rawValue, errorCode, finished, launch, id])
        }
    }

    func markConfirmed(id: String, launch: String) throws {
        try files.checkpoint("journal.markConfirmed")
        try open().write { db in
            try db.execute(sql: "UPDATE module_migrations SET confirmed_launch = ? WHERE migration_id = ? AND confirmed_launch IS NULL", arguments: [launch, id])
        }
    }
}
