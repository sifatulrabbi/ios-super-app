import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// The diagnostic report, from a real workspace: what it shows, and what it must never show.
struct DiagnosticsCollectorTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let otherWorkspaceID = "01BX5ZZKBKACTAV9WEVGEMMVRZ"
    static let userID = "user_01HZSECRETUSERID9XYZ"
    let fixture = ModuleDescriptor(id: ModuleID("dev.fixture"), displayName: "Fixture", systemImage: "square", releaseVersion: "1.2.3", storageSchemaVersion: 2, settingsSchemaVersion: 1, enabledByDefault: true)
    let other = ModuleDescriptor(id: ModuleID("dev.other"), displayName: "Other", systemImage: "square", releaseVersion: "0.1.0", storageSchemaVersion: 1, settingsSchemaVersion: 1, enabledByDefault: true)
    let collector = DiagnosticsCollector(app: .init(version: "1.0", build: "7", os: "iOS 26.0"), now: { 42 })

    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa27-\(UUID().uuidString)", isDirectory: true) }

    private func workspace(_ root: URL, accountID: String = userID, workspaceID: String = workspaceID) async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
        _ = try await service.prepare(accountID: accountID)
        try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID)
    }

    @Test func aReportShowsVersionsHealthSizesAndHistoryForThisAccountOnly() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let otherAccount = try await self.workspace(root, accountID: "user_other", workspaceID: Self.otherWorkspaceID)
        let data = try await workspace.storageRoot(for: fixture)
        try Data(repeating: 1, count: 1_000).write(to: data.appendingPathComponent("a.bin"))
        let elsewhere = try await otherAccount.storageRoot(for: fixture)
        try Data(repeating: 1, count: 50_000).write(to: elsewhere.appendingPathComponent("big.bin"))
        try SQL.exec(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), "INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, error_code, started_at_ms) VALUES ('m1', 'dev.fixture', 1, 2, 'failed', 'step_failed', 9)")

        let report = await collector.collect(
            modules: [
                ModuleStatus(descriptor: fixture, enabled: true, health: .failed(ModuleFailure(.startupFailed, message: "/private/var/secret/path"))),
                ModuleStatus(descriptor: other, enabled: false, health: nil),
            ],
            account: workspace.account,
            workspace: workspace
        )

        #expect(report.app == .init(version: "1.0", build: "7", os: "iOS 26.0"))
        #expect(report.account == .init(workspaceID: Self.workspaceID, userIDSuffix: "9XYZ"))
        #expect(report.modules.map(\.health) == ["failed", "off"])
        #expect(report.modules[0].failureCode == "startup_failed")
        #expect(report.modules[0].releaseVersion == "1.2.3")
        #expect(report.modules[0].storageBytes == 1_000, "Only this account's folder is counted")
        #expect(report.modules[1].storageBytes == nil)
        #expect(report.shell?.migrations.last == "workspace-v6-shell-settings")
        #expect(report.shell?.backupMarker == "none")
        #expect((report.shell?.databaseBytes ?? 0) > 0)
        #expect(report.migrations == [.init(moduleID: "dev.fixture", fromSchema: 1, toSchema: 2, state: "failed", errorCode: "step_failed", startedAtMilliseconds: 9)])
        #expect(report.problems == ["dev.fixture: startup_failed"])
    }

    @Test func aReportNeverCarriesTheUserIDFailureMessagesOrModuleContent() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        let data = try await workspace.storageRoot(for: fixture)
        try Data("PRIVATE-MODULE-CONTENT".utf8).write(to: data.appendingPathComponent("notes.txt"))
        try await workspace.settingsStorage(for: fixture).save(StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"secret":"PRIVATE-SETTING"}"#.utf8)))

        let report = await collector.collect(
            modules: [ModuleStatus(descriptor: fixture, enabled: true, health: .failed(ModuleFailure(.startupFailed, message: "token=abc123 at /Users/someone")))],
            account: workspace.account,
            workspace: workspace
        )
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)

        for secret in [Self.userID, "PRIVATE-MODULE-CONTENT", "PRIVATE-SETTING", "token=abc123", "/Users/someone"] {
            #expect(!json.contains(secret), "The report leaked \(secret)")
        }
    }

    /// From the ISA-27 review: one unreadable part used to drop the whole shell section, including the facts that still work.
    @Test func aMissingShellDatabaseStillReportsWhatCanBeKnown() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"))

        let report = await collector.collect(modules: [], account: workspace.account, workspace: workspace)

        #expect(report.shell == .init(migrations: [], databaseBytes: 0, backupMarker: "none"))
        #expect(report.problems == ["shell: migrations_unreadable", "shell: journal_unreadable"])
    }

    /// From the ISA-27 review: a malformed journal row trapped GRDB, crashing the screen meant for damaged data.
    @Test func aMalformedJournalRowIsSkippedAndFreeTextCodesAreNeverCopied() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)
        try SQL.exec(root.appendingPathComponent("Accounts/\(Self.workspaceID)/shell.sqlite"), """
            INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, started_at_ms) VALUES ('bad', 'dev.fixture', 'not a number', 2, 'started', 1);
            INSERT INTO module_migrations (migration_id, module_id, from_schema, to_schema, state, error_code, started_at_ms) VALUES ('odd', 'dev.fixture', 1, 2, 'failed', 'token=abc123 /Users/someone', 2);
            """)

        let migrations = try await workspace.moduleMigrations(limit: 10)

        #expect(migrations.count == 1)
        #expect(migrations.first?.errorCode == "invalid")
    }

    @Test func aClearedMigrationReadsAsHistoryNotAnError() {
        let cleared = DiagnosticReport.Migration(moduleID: "dev.fixture", fromSchema: 1, toSchema: 2, state: "failed", errorCode: "cleared", startedAtMilliseconds: 1)
        let failed = DiagnosticReport.Migration(moduleID: "dev.fixture", fromSchema: 1, toSchema: 2, state: "failed", errorCode: "step_failed", startedAtMilliseconds: 1)
        let done = DiagnosticReport.Migration(moduleID: "dev.fixture", fromSchema: 1, toSchema: 2, state: "completed", errorCode: nil, startedAtMilliseconds: 1)

        #expect(DiagnosticsView.label(for: cleared) == "dev.fixture v1→v2: cleared")
        #expect(DiagnosticsView.label(for: failed) == "dev.fixture v1→v2: failed (step_failed)")
        #expect(DiagnosticsView.label(for: done) == "dev.fixture v1→v2: completed")
    }

    @Test func storedCodesKeepOnlyASafeAlphabet() {
        #expect(ShellModuleWorkspace.safeCode("step_failed") == "step_failed")
        #expect(ShellModuleWorkspace.safeCode("dev.fixture") == "dev.fixture")
        #expect(ShellModuleWorkspace.safeCode("") == "invalid")
        #expect(ShellModuleWorkspace.safeCode("a b") == "invalid")
        #expect(ShellModuleWorkspace.safeCode(String(repeating: "a", count: 65)) == "invalid")
    }

    @Test func shellMigrationsAreListedInTheOrderTheyWereApplied() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try await workspace(root)

        #expect(try await workspace.shellMigrations() == ["workspace-v1", "workspace-v2-modules", "workspace-v3-sessions", "workspace-v4-module-migrations", "workspace-v5-notifications", "workspace-v6-shell-settings"])
    }

    @Test func withNoWorkspaceTheReportStillShowsTheAppAndModules() async {
        let report = await collector.collect(modules: [ModuleStatus(descriptor: fixture, enabled: true, health: .ready)], account: nil, workspace: nil)

        #expect(report.account == nil)
        #expect(report.shell == nil)
        #expect(report.modules.map(\.health) == ["ready"])
    }

    @Test func aStoppingModuleReportsTheFailureThatCausedIt() {
        #expect(DiagnosticsCollector.describe(.stopping(ModuleFailure(.startupTimeout)), enabled: true) == ("stopping", "startup_timeout"))
        #expect(DiagnosticsCollector.describe(.starting, enabled: true) == ("starting", nil))
        #expect(DiagnosticsCollector.describe(nil, enabled: true) == ("starting", nil))
        #expect(DiagnosticsCollector.describe(nil, enabled: false) == ("off", nil))
    }
}
