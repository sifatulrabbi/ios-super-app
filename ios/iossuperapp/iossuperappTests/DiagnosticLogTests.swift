import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// The diagnostic log: typed entries only, bounded on disk, read back newest first and per account.
struct DiagnosticLogTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let otherWorkspaceID = "01BX5ZZKBKACTAV9WEVGEMMVRZ"

    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa28-\(UUID().uuidString)", isDirectory: true) }

    private func bytesOnDisk(_ directory: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []).reduce(0) { total, file in
            total + ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0)
        }
    }

    @Test func entriesComeBackNewestFirstFilteredByLevel() async {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = Counter()
        let log = DiagnosticLog(directory: directory, now: { clock.next() })

        await log.record(.info, .setup, .localSetupError)
        await log.record(.warning, .session, .sessionProblem)
        await log.record(.error, .module, DiagnosticLog.Code(.startupFailed), moduleID: ModuleID("dev.fixture"))

        let recent = await log.recent(minimumLevel: .warning, limit: 10, workspaceID: nil)
        #expect(recent.map(\.code) == ["startup_failed", "session_problem"])
        #expect(recent.first?.moduleID == "dev.fixture")
        #expect(await log.recent(minimumLevel: .debug, limit: 2, workspaceID: nil).map(\.code) == ["startup_failed", "session_problem"])
    }

    /// From the ISA-28 review: one account's Diagnostics showed and exported another account's entries.
    @Test func eachAccountSeesItsOwnEntriesAndTheAppWideOnes() async {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)

        await log.record(.error, .module, DiagnosticLog.Code(.startupFailed), workspaceID: Self.workspaceID)
        await log.record(.error, .module, DiagnosticLog.Code(.startupTimeout), workspaceID: Self.otherWorkspaceID)
        await log.record(.error, .setup, .localSetupError)

        #expect(await log.recent(minimumLevel: .debug, limit: 10, workspaceID: Self.workspaceID).map(\.code) == ["local_setup_error", "startup_failed"])
        #expect(await log.recent(minimumLevel: .debug, limit: 10, workspaceID: nil).map(\.code) == ["local_setup_error"])
    }

    @Test func erasingAnAccountRemovesOnlyItsEntries() async {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory, maxFileBytes: 400)
        for _ in 0..<6 {
            await log.record(.error, .module, DiagnosticLog.Code(.startupFailed), workspaceID: Self.workspaceID)
            await log.record(.error, .module, DiagnosticLog.Code(.startupTimeout), workspaceID: Self.otherWorkspaceID)
        }
        await log.record(.error, .setup, .localSetupError)

        await log.purge(workspaceID: Self.workspaceID)

        let left = await log.recent(minimumLevel: .debug, limit: 100, workspaceID: Self.otherWorkspaceID)
        #expect(!left.isEmpty)
        #expect(left.allSatisfy { $0.workspaceID != Self.workspaceID })
        #expect(await log.recent(minimumLevel: .debug, limit: 100, workspaceID: Self.workspaceID).allSatisfy { $0.workspaceID == nil })
    }

    /// ISA-68 review: the host's reports are written from tasks the report starts, and an erase purges right after. A
    /// purge now waits for every entry posted before it, so none of them lands after it and outlives the account.
    @Test(.timeLimit(.minutes(1))) func everyEntryPostedBeforeAPurgeIsPurged() async {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)

        for _ in 0..<50 {
            log.post { await $0.recordExternalCleanupProblem(.failed, moduleID: ModuleID("dev.fixture"), workspaceID: Self.workspaceID) }
        }
        log.post { await $0.recordExternalCleanupProblem(.timedOut, moduleID: ModuleID("dev.fixture"), workspaceID: Self.otherWorkspaceID) }
        await log.purge(workspaceID: Self.workspaceID)

        #expect(await log.recent(minimumLevel: .debug, limit: 100, workspaceID: Self.workspaceID).isEmpty)
        #expect(await log.recent(minimumLevel: .debug, limit: 100, workspaceID: Self.otherWorkspaceID).count == 1, "Another account's entry is kept")
    }

    @Test func anInvalidModuleOrWorkspaceIDIsDroppedNotWritten() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)

        await log.record(.error, .module, DiagnosticLog.Code(.startupFailed), moduleID: ModuleID("not a module"), workspaceID: "token-abc123")

        let entry = await log.recent(minimumLevel: .debug, limit: 1, workspaceID: nil).first
        #expect(entry?.moduleID == nil)
        #expect(entry?.workspaceID == nil)
        let onDisk = try String(contentsOf: directory.appendingPathComponent("log-0.jsonl"), encoding: .utf8)
        #expect(!onDisk.contains("token-abc123"))
    }

    @Test func theLogStaysWithinTwoFilesAndDropsTheOldestEntries() async {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = Counter()
        let log = DiagnosticLog(directory: directory, maxFileBytes: 2_000, now: { clock.next() })

        for _ in 0..<200 { await log.record(.error, .module, DiagnosticLog.Code(.startupFailed), moduleID: ModuleID("dev.fixture")) }
        await log.record(.error, .setup, .localSetupError)

        #expect(bytesOnDisk(directory) <= 2 * 2_000)
        #expect(Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).isSubset(of: ["log-0.jsonl", "log-1.jsonl"]))
        let recent = await log.recent(minimumLevel: .debug, limit: 1_000, workspaceID: nil)
        #expect(recent.first?.code == "local_setup_error", "The newest survives")
        #expect(recent.count < 201, "The oldest were rotated out")
        #expect(recent.last.map { $0.time > 1 } == true)
    }

    /// From the ISA-28 review: a line cut off by a crash swallowed the next entry, and a split UTF-8 character hid the file.
    @Test func aDamagedLineLosesOnlyItself() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        await log.record(.error, .setup, .localSetupError)
        let file = directory.appendingPathComponent("log-0.jsonl")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"time\":5,\"lev".utf8) + Data([0xE2, 0x82]))
        try handle.close()
        await log.record(.warning, .session, .sessionProblem)

        #expect(await log.recent(minimumLevel: .debug, limit: 10, workspaceID: nil).map(\.code) == ["session_problem", "local_setup_error"])
    }

    /// From the ISA-28 review: any failure to open the current file used to replace it, losing its history.
    @Test func aCurrentFileThatCannotBeOpenedIsLeftAlone() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A directory where the file should be: it exists, but can't be opened for writing.
        let blocked = directory.appendingPathComponent("log-0.jsonl/kept.txt")
        try FileManager.default.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("history".utf8).write(to: blocked)
        let log = DiagnosticLog(directory: directory)

        await log.record(.error, .setup, .localSetupError)

        #expect(try String(contentsOf: blocked, encoding: .utf8) == "history")
    }

    @Test func theFirstWriteNeverRemovesAnOlderFile() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"time":1,"level":"error","category":"setup","code":"local_setup_error"}"#.utf8 + [0x0A]).write(to: directory.appendingPathComponent("log-1.jsonl"))
        let log = DiagnosticLog(directory: directory, maxFileBytes: 10)

        await log.record(.warning, .session, .sessionProblem)

        #expect(await log.recent(minimumLevel: .debug, limit: 10, workspaceID: nil).map(\.code) == ["session_problem", "local_setup_error"])
    }
}

private final class Counter: Sendable {
    private let value = Mutex<Int64>(0)
    func next() -> Int64 { value.withLock { $0 += 1; return $0 } }
}
