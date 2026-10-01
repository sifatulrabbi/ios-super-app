import Foundation
import GRDB
import Testing
@testable import iossuperapp

/// The last-good copy of `shell.sqlite` taken before a release migration, on real SQLite files.
struct ShellDatabaseBackupTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("isa21-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func database(in folder: URL, rows: [String] = ["first"]) throws -> (URL, DatabaseQueue) {
        let url = folder.appendingPathComponent("shell.sqlite")
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE notes (text TEXT NOT NULL)")
            for row in rows { try db.execute(sql: "INSERT INTO notes (text) VALUES (?)", arguments: [row]) }
        }
        return (url, queue)
    }

    private func notes(at url: URL) throws -> [String] {
        try DatabaseQueue(path: url.path).read { try String.fetchAll($0, sql: "SELECT text FROM notes ORDER BY rowid") }
    }

    @Test func takesACheckedCopyAndLeavesNoTemporaryFile() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (url, queue) = try database(in: folder, rows: ["first", "second"])
        let backup = ShellDatabaseBackup(databaseURL: url)

        try backup.take(from: queue)

        #expect(try notes(at: backup.backupURL) == ["first", "second"])
        #expect(!FileManager.default.fileExists(atPath: backup.temporaryURL.path))
    }

    /// Copying only the main file would miss committed pages still in the WAL; the online backup includes them.
    @Test func includesWritesStillInTheWriteAheadLog() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("shell.sqlite")
        var configuration = Configuration()
        configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA wal_autocheckpoint = 0") }
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        try pool.write { db in
            try db.execute(sql: "CREATE TABLE notes (text TEXT NOT NULL)")
            try db.execute(sql: "INSERT INTO notes (text) VALUES ('only in the WAL')")
        }
        #expect(FileManager.default.fileExists(atPath: url.path + "-wal"))

        try ShellDatabaseBackup(databaseURL: url).take(from: pool)

        #expect(try notes(at: folder.appendingPathComponent("shell.backup.sqlite")) == ["only in the WAL"])
    }

    @Test func aKillBeforeTheRenameLeavesNoBackupThatLooksGood() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (url, queue) = try database(in: folder)
        struct Killed: Error {}
        var backup = ShellDatabaseBackup(databaseURL: url)
        backup.afterCopy = { throw Killed() }

        #expect(throws: LocalSetupError.shellBackupFailed) { try backup.take(from: queue) }

        #expect(!FileManager.default.fileExists(atPath: backup.backupURL.path))
        #expect(!FileManager.default.fileExists(atPath: backup.temporaryURL.path))
    }

    @Test func aStaleTemporaryFileFromAnEarlierKillIsReplaced() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (url, queue) = try database(in: folder)
        let backup = ShellDatabaseBackup(databaseURL: url)
        try Data("half a file".utf8).write(to: backup.temporaryURL)

        try backup.take(from: queue)

        #expect(try notes(at: backup.backupURL) == ["first"])
    }

    @Test func tooLittleFreeSpaceRefusesBeforeCopying() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (url, queue) = try database(in: folder)
        var backup = ShellDatabaseBackup(databaseURL: url)
        backup.availableCapacity = { _ in 10 }

        #expect(throws: LocalSetupError.shellBackupFailed) { try backup.take(from: queue) }
        #expect(!FileManager.default.fileExists(atPath: backup.backupURL.path))
    }

    @Test func aNewBackupReplacesTheOldOne() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (url, queue) = try database(in: folder)
        let backup = ShellDatabaseBackup(databaseURL: url)
        try backup.take(from: queue)
        try queue.write { try $0.execute(sql: "INSERT INTO notes (text) VALUES ('later')") }

        try backup.take(from: queue)

        #expect(try notes(at: backup.backupURL) == ["first", "later"])
    }

    /// Restoring under a stale WAL would replay old frames onto the restored file, so the side files move aside too.
    @Test func restoreMovesTheDatabaseAndItsSideFilesAsideThenPutsTheBackupInPlace() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("shell.sqlite")
        do {
            let (_, queue) = try database(in: folder, rows: ["good"])
            try ShellDatabaseBackup(databaseURL: url).take(from: queue)
        }
        // A newer, broken state with side files beside it.
        try Data("garbage".utf8).write(to: url)
        for side in ["-wal", "-shm", "-journal"] { try Data("stale".utf8).write(to: URL(fileURLWithPath: url.path + side)) }

        let movedAside = try ShellDatabaseBackup(databaseURL: url).restore(stamp: "1800000000000")

        #expect(try notes(at: url) == ["good"])
        for side in ["-wal", "-shm", "-journal"] { #expect(!FileManager.default.fileExists(atPath: url.path + side)) }
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: movedAside.path)) == ["shell.sqlite", "shell.sqlite-wal", "shell.sqlite-shm", "shell.sqlite-journal"], "Nothing is deleted")
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("shell.backup.sqlite").path), "The backup stays for another try")
    }

    @Test func restoreWithoutABackupChangesNothing() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (url, _) = try database(in: folder)

        #expect(throws: LocalSetupError.noShellBackup) { try ShellDatabaseBackup(databaseURL: url).restore(stamp: "1") }
        #expect(try notes(at: url) == ["first"])
    }

    @Test func discardRemovesTheBackup() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (url, queue) = try database(in: folder)
        let backup = ShellDatabaseBackup(databaseURL: url)
        try backup.take(from: queue)

        try backup.discard()

        #expect(!FileManager.default.fileExists(atPath: backup.backupURL.path))
    }
}
