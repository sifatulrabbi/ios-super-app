import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// The export: one redacted JSON file, never over its size cap, saying what it left out.
struct DiagnosticExportTests {
    private func report(errors: Int, migrations: Int = 0) -> DiagnosticReport {
        DiagnosticReport(
            generatedAtMilliseconds: 1,
            app: .init(version: "1.0", build: "1", os: "iOS 26.0"),
            account: .init(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", userIDSuffix: "WXYZ"),
            modules: [],
            shell: nil,
            migrations: (0..<migrations).map { .init(moduleID: "dev.fixture", fromSchema: 1, toSchema: 2, state: "completed", errorCode: nil, startedAtMilliseconds: Int64($0)) },
            problems: [],
            recentErrors: (0..<errors).map { .init(time: Int64(errors - $0), level: .error, category: "module", code: "entry_\($0)", message: String(repeating: "m", count: 200), workspaceID: nil) }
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
        let data = try DiagnosticExport.encode(report(errors: 200), cap: cap)
        let decoded = try JSONDecoder().decode(DiagnosticReport.self, from: data)

        #expect(data.count <= cap)
        #expect(decoded.recentErrors.first?.code == "entry_0", "The newest entries are kept")
        #expect(!decoded.recentErrors.contains { $0.code == "entry_199" })
        #expect(decoded.omittedEntries == 200 - decoded.recentErrors.count)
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

    @Test func theExportHasNoSecretsTheLogWouldHaveRedacted() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("isa28-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory)
        await log.record(.error, category: "auth", code: "refresh_failed", message: "token=abc123 Bearer qqq someone@example.com pin 004286")
        let collector = DiagnosticsCollector(app: .init(version: "1", build: "1", os: "iOS"))

        let report = await collector.collect(modules: [], account: nil, workspace: nil, log: log)
        let text = String(decoding: try DiagnosticExport.encode(report), as: UTF8.self)

        #expect(report.recentErrors.map(\.code) == ["refresh_failed"])
        for secret in ["abc123", "qqq", "someone@example.com", "004286"] { #expect(!text.contains(secret)) }
    }

    @Test func aFailureIsReportedOnceWhenItHappensNotOnEveryChange() {
        let descriptor = ModuleDescriptor(id: ModuleID("dev.fixture"), displayName: "Fixture", systemImage: "square", releaseVersion: "1", storageSchemaVersion: 1, settingsSchemaVersion: 1, enabledByDefault: true)
        let starting = [ModuleTile(descriptor: descriptor, health: .starting, badge: nil)]
        let failed = [ModuleTile(descriptor: descriptor, health: .failed(ModuleFailure(.startupFailed)), badge: nil)]
        let failedWithBadge = [ModuleTile(descriptor: descriptor, health: .failed(ModuleFailure(.startupFailed)), badge: 3)]

        #expect(ModuleFailureEvents.newFailures(old: starting, new: failed).map { $0.1.code } == [.startupFailed])
        #expect(ModuleFailureEvents.newFailures(old: failed, new: failedWithBadge).isEmpty, "Still failed is not a new failure")
        #expect(ModuleFailureEvents.newFailures(old: failed, new: starting).isEmpty)
        #expect(ModuleFailureEvents.newFailures(old: [], new: failed).count == 1)
    }
}
