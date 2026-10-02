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

    /// A live database with side files, and a good backup beside it.
    private func brokenLiveWithGoodBackup(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("shell.sqlite")
        do {
            let (_, queue) = try database(in: folder, rows: ["good"])
            try ShellDatabaseBackup(databaseURL: url).take(from: queue)
        }
        try Data("current".utf8).write(to: url)
        try Data("current wal".utf8).write(to: URL(fileURLWithPath: url.path + "-wal"))
        return url
    }

    /// From the ISA-29 data-safety review: restore moved the live files aside before copying, so a failed copy (likely on
    /// a full disk) left no live database at all.
    @Test func aFailedCopyLeavesEverythingLiveWhereItWas() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try brokenLiveWithGoodBackup(in: folder)
        struct DiskFull: Error {}
        var backup = ShellDatabaseBackup(databaseURL: url)
        backup.copyBackup = { _, _ in throw DiskFull() }

        #expect(throws: DiskFull.self) { try backup.restore(stamp: "1") }

        #expect(try String(contentsOf: url, encoding: .utf8) == "current")
        #expect(try String(contentsOf: URL(fileURLWithPath: url.path + "-wal"), encoding: .utf8) == "current wal")
        #expect(!FileManager.default.fileExists(atPath: backup.restoreMarkerURL.path))
        #expect(!FileManager.default.fileExists(atPath: backup.restoringURL.path))
    }

    @Test func aKillAfterTheMarkerIsFinishedOnTheNextOpenIntoOneFolder() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try brokenLiveWithGoodBackup(in: folder)
        struct Killed: Error {}
        var dying = ShellDatabaseBackup(databaseURL: url)
        dying.afterRestoreMarker = { throw Killed() }
        #expect(throws: Killed.self) { try dying.restore(stamp: "7") }

        try ShellDatabaseBackup(databaseURL: url).finishInterruptedRestore()

        #expect(try notes(at: url) == ["good"])
        let aside = folder.appendingPathComponent("shell.broken-7")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: aside.path)) == ["shell.sqlite", "shell.sqlite-wal"], "The old database keeps its WAL beside it")
        #expect(!FileManager.default.fileExists(atPath: dying.restoreMarkerURL.path))
    }

    /// From the ISA-29 data-safety review: a kill between moves split a database from its WAL across two folders.
    @Test func aKillPartWayThroughTheMovesStillEndsInOneFolder() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try brokenLiveWithGoodBackup(in: folder)
        struct Killed: Error {}
        var dying = ShellDatabaseBackup(databaseURL: url)
        dying.afterRestoreMarker = { throw Killed() }
        #expect(throws: Killed.self) { try dying.restore(stamp: "9") }
        // As if the kill came after the WAL moved but before the database did.
        let aside = folder.appendingPathComponent("shell.broken-9", isDirectory: true)
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: URL(fileURLWithPath: url.path + "-wal"), to: aside.appendingPathComponent("shell.sqlite-wal"))

        try ShellDatabaseBackup(databaseURL: url).finishInterruptedRestore()

        #expect(try notes(at: url) == ["good"])
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: aside.path)) == ["shell.sqlite", "shell.sqlite-wal"])
    }

    /// From the ISA-29 delta review: a second restore after a move failed partway started a new folder, splitting the
    /// database from the WAL already moved into the first.
    @Test func aRestoreAfterOneThatFailedPartwayFinishesIntoTheSameFolder() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try brokenLiveWithGoodBackup(in: folder)
        struct IOError: Error {}
        var flaky = ShellDatabaseBackup(databaseURL: url)
        flaky.moveFile = { from, to in
            if from.lastPathComponent == "shell.sqlite" { throw IOError() }
            try FileManager.default.moveItem(at: from, to: to)
        }
        #expect(throws: IOError.self) { try flaky.restore(stamp: "A") }

        try ShellDatabaseBackup(databaseURL: url).restore(stamp: "B")

        #expect(try notes(at: url) == ["good"])
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("shell.broken-A").path)) == ["shell.sqlite", "shell.sqlite-wal"])
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("shell.broken-B").path))
    }

    /// ISA-36 fault table, row R2. Kill after `.restoring` was written, before the marker: nothing live changed, so the next
    /// open finishes nothing. The stale copy stays until the next `restore`, which replaces it before using it.
    @Test(.timeLimit(.minutes(1))) func aKillBeforeTheRestoreMarkerChangesNothingLiveAndTheNextRestoreStartsClean() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try brokenLiveWithGoodBackup(in: folder)
        let backup = ShellDatabaseBackup(databaseURL: url)
        // Half a copy, as a kill midway through writing it would leave.
        try Data("half a copy".utf8).write(to: backup.restoringURL)

        try ShellDatabaseBackup(databaseURL: url).finishInterruptedRestore()

        #expect(try String(contentsOf: url, encoding: .utf8) == "current")
        #expect(try String(contentsOf: URL(fileURLWithPath: url.path + "-wal"), encoding: .utf8) == "current wal")
        #expect(FileManager.default.fileExists(atPath: backup.restoringURL.path), "Only the next restore removes it")
        #expect(try !FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix("shell.broken-") })

        try ShellDatabaseBackup(databaseURL: url).restore(stamp: "2")

        #expect(try notes(at: url) == ["good"], "The half copy was never promoted")
        #expect(!FileManager.default.fileExists(atPath: backup.restoringURL.path))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("shell.broken-2").path)) == ["shell.sqlite", "shell.sqlite-wal"])
    }

    /// ISA-36 fault table, row R6. Kill after the copy was renamed in, before the marker was removed: the next open only
    /// removes the marker. The restored database stays live and nothing else moves.
    @Test(.timeLimit(.minutes(1))) func aKillAfterTheRenameInBeforeTheMarkerIsRemovedOnlyRemovesTheMarker() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try brokenLiveWithGoodBackup(in: folder)
        let backup = ShellDatabaseBackup(databaseURL: url)
        try backup.restore(stamp: "7")
        // The marker as `restore` wrote it, put back: the state a kill just before its removal leaves.
        try Data(#"{"stamp":"7"}"#.utf8).write(to: backup.restoreMarkerURL)
        let restored = try Data(contentsOf: url)

        try ShellDatabaseBackup(databaseURL: url).finishInterruptedRestore()

        #expect(!FileManager.default.fileExists(atPath: backup.restoreMarkerURL.path))
        #expect(try Data(contentsOf: url) == restored, "The restored database stays live")
        #expect(try notes(at: url) == ["good"])
        let aside = folder.appendingPathComponent("shell.broken-7")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: aside.path)) == ["shell.sqlite", "shell.sqlite-wal"], "Nothing more moved aside")
        #expect(try String(contentsOf: aside.appendingPathComponent("shell.sqlite"), encoding: .utf8) == "current")
        #expect(FileManager.default.fileExists(atPath: backup.backupURL.path))
    }

    @Test func aCopyThatFailsItsCheckReportsTheSourceAsCorrupt() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (url, queue) = try database(in: folder)
        var backup = ShellDatabaseBackup(databaseURL: url)
        backup.checkCopy = { _ in false }

        #expect(throws: LocalSetupError.shellDatabaseCorrupt) { try backup.take(from: queue) }
        #expect(!FileManager.default.fileExists(atPath: backup.backupURL.path))
        #expect(!FileManager.default.fileExists(atPath: backup.temporaryURL.path))
    }

    @Test func anUnreadableRestoreMarkerMovesNothing() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try brokenLiveWithGoodBackup(in: folder)
        let backup = ShellDatabaseBackup(databaseURL: url)
        try Data("{".utf8).write(to: backup.restoreMarkerURL)

        #expect(throws: LocalSetupError.damagedWorkspace) { try backup.finishInterruptedRestore() }
        #expect(try String(contentsOf: url, encoding: .utf8) == "current")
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
