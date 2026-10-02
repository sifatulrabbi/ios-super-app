import Foundation
import GRDB

/// The last-good copy of one account's `shell.sqlite`, taken before a release migration.
///
/// The copy uses SQLite's online backup, which produces a consistent snapshot including committed pages still in a WAL file;
/// copying the main file alone would not. It is written to a temporary file, checked, and only then renamed, so a kill midway
/// never leaves a half file that looks like the last good copy.
nonisolated struct ShellDatabaseBackup {
    let databaseURL: URL
    /// Free bytes on the database's volume. Replaceable in tests.
    var availableCapacity: (URL) throws -> Int64 = { url in
        Int64(try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0)
    }
    /// Runs between the checked copy and the rename. Tests use it to stand in for the app being killed there.
    var afterCopy: () throws -> Void = {}
    /// Checks a database after a migration. Replaceable in tests, to reach the failed-check path.
    var checkIntegrity: (any DatabaseReader) throws -> Bool = { database in
        try database.read { try String.fetchOne($0, sql: "PRAGMA quick_check") } == "ok"
    }

    var backupURL: URL { databaseURL.deletingLastPathComponent().appendingPathComponent("shell.backup.sqlite") }
    var temporaryURL: URL { databaseURL.deletingLastPathComponent().appendingPathComponent("shell.backup.sqlite.tmp") }
    var markerURL: URL { databaseURL.deletingLastPathComponent().appendingPathComponent("shell.migration.json") }

    /// What the backup's migration reached. A failed, partly applied, or unchecked migration leaves `migrating`; only
    /// `migrated` lets the next release replace the backup with a fresh copy.
    enum MarkerState: String, Codable { case migrating, migrated }

    enum MarkerReading: Equatable {
        case absent
        /// A migration started and was never confirmed: the backup is from before it.
        case unresolved
        case finished
        /// The marker exists but can't be read. Treated like `unresolved`, so the backup is kept rather than replaced.
        case unreadable
    }

    private struct MarkerFile: Codable { var state: MarkerState }

    func readMarker() -> MarkerReading {
        guard FileManager.default.fileExists(atPath: markerURL.path) else { return .absent }
        guard let data = try? Data(contentsOf: markerURL), let file = try? JSONDecoder().decode(MarkerFile.self, from: data) else { return .unreadable }
        return file.state == .migrated ? .finished : .unresolved
    }

    func writeMarker(_ state: MarkerState) throws {
        try JSONEncoder().encode(MarkerFile(state: state)).write(to: markerURL, options: [.atomic, .completeFileProtection])
    }

    /// Takes a checked backup, replacing any earlier one. Throws `shellBackupFailed`, leaving no temporary file, if it can't.
    func take(from source: any DatabaseReader) throws {
        let files = FileManager.default
        try? files.removeItem(at: temporaryURL)
        do {
            let needed = 2 * databaseFootprint()
            guard try availableCapacity(databaseURL.deletingLastPathComponent()) >= needed else { throw LocalSetupError.shellBackupFailed }
            do {
                let copy = try DatabaseQueue(path: temporaryURL.path)
                try source.backup(to: copy)
                // A copy that fails its check means the source itself is damaged, not that space ran out.
                guard try checkCopy(copy) else { throw LocalSetupError.shellDatabaseCorrupt }
                try copy.close()
            }
            try afterCopy()
            try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: temporaryURL.path)
            if files.fileExists(atPath: backupURL.path) {
                _ = try files.replaceItemAt(backupURL, withItemAt: temporaryURL)
            } else {
                try files.moveItem(at: temporaryURL, to: backupURL)
            }
        } catch {
            try? files.removeItem(at: temporaryURL)
            throw error as? LocalSetupError == .shellDatabaseCorrupt ? LocalSetupError.shellDatabaseCorrupt : LocalSetupError.shellBackupFailed
        }
    }

    /// Removes the backup. For account removal (ISA-6, not built yet); the backup is otherwise kept until a later release replaces it.
    func discard() throws {
        if FileManager.default.fileExists(atPath: backupURL.path) {
            try FileManager.default.removeItem(at: backupURL)
        }
    }

    var restoringURL: URL { URL(fileURLWithPath: databaseURL.path + ".restoring") }
    var restoreMarkerURL: URL { databaseURL.deletingLastPathComponent().appendingPathComponent("shell.restore.json") }
    /// Copies the backup to `.restoring`. Replaceable in tests, to reach the failed-copy path.
    var copyBackup: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }
    /// Moves a live file aside. Replaceable in tests, to reach a move that fails partway.
    var moveFile: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }
    /// Checks the fresh backup copy. Replaceable in tests, to reach the corrupt-source path.
    var checkCopy: (DatabaseQueue) throws -> Bool = { copy in try copy.read { try String.fetchOne($0, sql: "PRAGMA quick_check") } == "ok" }
    /// Runs once the restore marker is written, before anything live moves. Tests use it to stand in for a kill there.
    var afterRestoreMarker: () throws -> Void = {}

    private struct RestoreMarker: Codable { var stamp: String }

    /// Puts the backup back in place, in two steps so the live database is never missing for good. First the backup is
    /// copied to `.restoring`; a failure there changes nothing live. Then a restore marker is written, the current database
    /// and its `-wal`, `-shm`, and `-journal` files move into `shell.broken-<stamp>/` (never deleted; restoring under a stale
    /// WAL would replay old frames onto the backup), and the copy is renamed into place. A kill after the marker is
    /// finished by `finishInterruptedRestore()` on the next open, into the same folder, so a database never parts from its
    /// WAL. The backup itself stays, so a restore can be tried again. Returns the folder holding what was moved aside.
    @discardableResult
    func restore(stamp: String) throws -> URL {
        let files = FileManager.default
        guard files.fileExists(atPath: backupURL.path) else { throw LocalSetupError.noShellBackup }
        // An earlier attempt that stopped partway is finished first, into its own folder: starting over under a new stamp
        // could put a database in one folder and the WAL already moved in another (ISA-29 delta review).
        if let unfinished = try readRestoreMarker() { return try finishRestore(stamp: unfinished.stamp) }
        try? files.removeItem(at: restoringURL)
        do {
            try copyBackup(backupURL, restoringURL)
            try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: restoringURL.path)
            // On disk before the marker says it may be renamed in, so a power loss can't promote a half-written copy.
            let handle = try FileHandle(forUpdating: restoringURL)
            defer { try? handle.close() }
            try handle.synchronize()
        } catch {
            try? files.removeItem(at: restoringURL)
            throw error
        }
        try JSONEncoder().encode(RestoreMarker(stamp: stamp)).write(to: restoreMarkerURL, options: [.atomic, .completeFileProtection])
        try afterRestoreMarker()
        return try finishRestore(stamp: stamp)
    }

    /// Finishes a restore a kill interrupted after its marker was written. Does nothing when there is no marker. An
    /// unreadable marker leaves every file as it is and reports the workspace damaged, rather than guessing.
    func finishInterruptedRestore() throws {
        guard let marker = try readRestoreMarker() else { return }
        try finishRestore(stamp: marker.stamp)
    }

    /// nil when there is no restore marker; throws `damagedWorkspace` when there is one that can't be read.
    private func readRestoreMarker() throws -> RestoreMarker? {
        guard FileManager.default.fileExists(atPath: restoreMarkerURL.path) else { return nil }
        guard let data = try? Data(contentsOf: restoreMarkerURL), let marker = try? JSONDecoder().decode(RestoreMarker.self, from: data) else {
            throw LocalSetupError.damagedWorkspace
        }
        return marker
    }

    /// Idempotent: each step checks what is already done, so running it again after a kill picks up where it stopped.
    @discardableResult
    private func finishRestore(stamp: String) throws -> URL {
        let files = FileManager.default
        let aside = databaseURL.deletingLastPathComponent().appendingPathComponent("shell.broken-\(stamp)", isDirectory: true)
        try files.createDirectory(at: aside, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        // Until the copy is renamed in, whatever is under the live names is the old state and goes aside.
        if files.fileExists(atPath: restoringURL.path) {
            for suffix in ["-wal", "-shm", "-journal", ""] {
                let file = URL(fileURLWithPath: databaseURL.path + suffix)
                guard files.fileExists(atPath: file.path) else { continue }
                // A name already taken (a file something created after an earlier attempt) gets a numbered twin, so a stray
                // file can never block finishing the restore and nothing is overwritten.
                var target = aside.appendingPathComponent(file.lastPathComponent)
                var copy = 1
                while files.fileExists(atPath: target.path) {
                    target = aside.appendingPathComponent("\(file.lastPathComponent).\(copy)")
                    copy += 1
                }
                try moveFile(file, target)
            }
            try files.moveItem(at: restoringURL, to: databaseURL)
        }
        try files.removeItem(at: restoreMarkerURL)
        return aside
    }

    private func databaseFootprint() -> Int64 {
        ["", "-wal"].reduce(0) { total, suffix in
            let size = (try? FileManager.default.attributesOfItem(atPath: databaseURL.path + suffix)[.size] as? Int64) ?? 0
            return total + (size ?? 0)
        }
    }
}
