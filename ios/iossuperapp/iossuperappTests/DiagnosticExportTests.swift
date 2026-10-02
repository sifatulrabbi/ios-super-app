import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// The export: one JSON file, never over its size cap, saying what it left out.
struct DiagnosticExportTests {
    private func report(errors: Int, migrations: Int = 0, modules: Int = 0) -> DiagnosticReport {
        DiagnosticReport(
            generatedAtMilliseconds: 1,
            app: .init(version: "1.0", build: "1", os: "iOS 26.0"),
            account: .init(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", userIDSuffix: "WXYZ"),
            modules: (0..<modules).map { .init(id: "dev.m\($0)", name: String(repeating: "n", count: 200), releaseVersion: "1", storageSchemaVersion: 1, enabled: true, health: "ready", failureCode: nil, storageBytes: nil) },
            shell: nil,
            migrations: (0..<migrations).map { .init(moduleID: "dev.fixture", fromSchema: 1, toSchema: 2, state: "completed", errorCode: nil, startedAtMilliseconds: Int64($0)) },
            problems: [],
            recentErrors: (0..<errors).map { .init(time: Int64(errors - $0), level: .error, category: .module, code: "entry_\($0)", moduleID: "dev.fixture", workspaceID: nil) }
        )
    }

    @Test func aSmallReportIsExportedWhole() throws {
        let data = try DiagnosticExport.encode(report(errors: 3))
        let decoded = try JSONDecoder().decode(DiagnosticReport.self, from: data)

        #expect(decoded.recentErrors.count == 3)
        #expect(decoded.omittedEntries == nil)
    }

    @Test func aLargeReportIsCutToTheCapOldestEntriesFirstAndSaysSo() throws {
        let cap = 20_000
        let data = try DiagnosticExport.encode(report(errors: 300), cap: cap)
        let decoded = try JSONDecoder().decode(DiagnosticReport.self, from: data)

        #expect(data.count <= cap)
        #expect(decoded.recentErrors.first?.code == "entry_0", "The newest entries are kept")
        #expect(!decoded.recentErrors.contains { $0.code == "entry_299" })
        #expect(decoded.omittedEntries == 300 - decoded.recentErrors.count)
    }

    @Test func migrationHistoryGoesOnlyAfterEveryLogEntry() throws {
        let cap = 6_000
        let data = try DiagnosticExport.encode(report(errors: 20, migrations: 60), cap: cap)
        let decoded = try JSONDecoder().decode(DiagnosticReport.self, from: data)

        #expect(data.count <= cap)
        #expect(decoded.recentErrors.isEmpty)
        #expect(decoded.migrations.count < 60)
        #expect(decoded.omittedEntries == 20 + (60 - decoded.migrations.count))
    }

    /// From the ISA-28 review: with nothing left to drop, the export silently went over its cap.
    @Test func aReportThatCannotFitIsRefusedRatherThanExceedingTheCap() {
        #expect(throws: DiagnosticExport.TooLarge.self) { try DiagnosticExport.encode(report(errors: 5, modules: 40), cap: 2_000) }
    }

    /// From the ISA-28 review: every visit to Diagnostics left another file in tmp.
    @Test func exportsReuseOneFileThatIsRemovedAfterwards() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("isa28-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try DiagnosticExport.write(report(errors: 1), to: directory)
        let second = try DiagnosticExport.write(report(errors: 2), to: directory)
        #expect(first == second)
        #expect(try FileManager.default.contentsOfDirectory(atPath: first.deletingLastPathComponent().path) == ["diagnostics.json"])

        DiagnosticExport.remove(in: directory)
        #expect(!FileManager.default.fileExists(atPath: first.path))
    }
}
