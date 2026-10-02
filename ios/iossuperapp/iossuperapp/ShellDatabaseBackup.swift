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
                guard try copy.read({ try String.fetchOne($0, sql: "PRAGMA quick_check") }) == "ok" else { throw LocalSetupError.shellBackupFailed }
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
            throw LocalSetupError.shellBackupFailed
        }
    }

    /// Removes the backup. For account removal (ISA-6, not built yet); the backup is otherwise kept until a later release replaces it.
    func discard() throws {
        if FileManager.default.fileExists(atPath: backupURL.path) {
            try FileManager.default.removeItem(at: backupURL)
        }
    }

    /// Puts the backup back in place. The current database and its `-wal`, `-shm`, and `-journal` files move into
    /// `shell.broken-<stamp>/` rather than being deleted; restoring under a stale WAL would replay old frames onto the backup.
    /// The backup itself stays, so a restore can be tried again. Returns the folder holding what was moved aside.
    @discardableResult
    func restore(stamp: String) throws -> URL {
        let files = FileManager.default
        guard files.fileExists(atPath: backupURL.path) else { throw LocalSetupError.noShellBackup }
        let aside = databaseURL.deletingLastPathComponent().appendingPathComponent("shell.broken-\(stamp)", isDirectory: true)
        try files.createDirectory(at: aside, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let file = URL(fileURLWithPath: databaseURL.path + suffix)
            if files.fileExists(atPath: file.path) {
                try files.moveItem(at: file, to: aside.appendingPathComponent(file.lastPathComponent))
            }
        }
        // Copy under a temporary name first, so a failed copy never leaves a partial file under the live name.
        let incoming = URL(fileURLWithPath: databaseURL.path + ".restoring")
        try? files.removeItem(at: incoming)
        try files.copyItem(at: backupURL, to: incoming)
        try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: incoming.path)
        try files.moveItem(at: incoming, to: databaseURL)
        return aside
    }

    private func databaseFootprint() -> Int64 {
        ["", "-wal"].reduce(0) { total, suffix in
            let size = (try? FileManager.default.attributesOfItem(atPath: databaseURL.path + suffix)[.size] as? Int64) ?? 0
            return total + (size ?? 0)
        }
    }
}
