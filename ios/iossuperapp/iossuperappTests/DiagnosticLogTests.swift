import Foundation
import Synchronization
import Testing
@testable import iossuperapp

/// The diagnostic log: bounded on disk, redacted before it is written, and read back newest first.
struct DiagnosticLogTests {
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

        await log.record(.info, category: "app", code: "launched")
        await log.record(.warning, category: "session", code: "session_problem", message: "Could not restore Recents.")
        await log.record(.error, category: "module", code: "startup_failed", message: "dev.fixture")

        let recent = await log.recent(minimumLevel: .warning, limit: 10)
        #expect(recent.map(\.code) == ["startup_failed", "session_problem"])
        #expect(recent.first?.message == "dev.fixture")
        #expect(await log.recent(minimumLevel: .info, limit: 2).map(\.code) == ["startup_failed", "session_problem"])
    }

    @Test func aMessageIsRedactedBeforeItIsWritten() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)

        await log.record(.error, category: "auth", code: "refresh_failed", message: "Bearer abc123 for someone@example.com, pin 004286")

        let onDisk = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        for secret in ["abc123", "someone@example.com", "004286"] { #expect(!onDisk.contains(secret)) }
        #expect(onDisk.contains("refresh_failed"))
    }

    @Test func codesAndCategoriesCannotCarryFreeText() async {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)

        await log.record(.error, category: "module free text", code: "token=abc /Users/me")

        let entry = await log.recent(minimumLevel: .debug, limit: 1).first
        #expect(entry?.category == "invalid")
        #expect(entry?.code == "invalid")
    }

    @Test func theLogStaysWithinTwoFilesAndDropsTheOldestEntries() async {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clock = Counter()
        let log = DiagnosticLog(directory: directory, maxFileBytes: 2_000, now: { clock.next() })

        for index in 0..<200 { await log.record(.error, category: "test", code: "entry_\(index)", message: String(repeating: "x", count: 40)) }

        #expect(bytesOnDisk(directory) <= 2 * 2_000)
        #expect(Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).isSubset(of: ["log-0.jsonl", "log-1.jsonl"]))
        let recent = await log.recent(minimumLevel: .debug, limit: 1_000)
        #expect(recent.first?.code == "entry_199", "The newest survives")
        #expect(!recent.contains { $0.code == "entry_0" }, "The oldest was rotated out")
    }

    @Test func aDamagedLineIsSkippedNotFatal() async throws {
        let directory = directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        await log.record(.error, category: "a", code: "first")
        let file = directory.appendingPathComponent("log-0.jsonl")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{not json\n".utf8))
        try handle.close()
        await log.record(.error, category: "a", code: "second")

        #expect(await log.recent(minimumLevel: .debug, limit: 10).map(\.code) == ["second", "first"])
    }
}

private final class Counter: Sendable {
    private let value = Mutex<Int64>(0)
    func next() -> Int64 { value.withLock { $0 += 1; return $0 } }
}
