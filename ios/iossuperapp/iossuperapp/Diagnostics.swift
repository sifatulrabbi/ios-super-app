import Foundation
import GRDB
import ModuleKit
import ModuleHost

/// What the Diagnostics screen shows and, from ISA-11's second slice, what export writes. Every field is a structured,
/// safe value: identifiers are shortened, failures are codes (their free-text messages can hold paths), and module data
/// appears only as byte counts, never content.
nonisolated struct DiagnosticReport: Codable, Equatable, Sendable {
    static let schemaVersion = 1

    struct App: Codable, Equatable, Sendable {
        var version: String
        var build: String
        var os: String
    }

    struct Account: Codable, Equatable, Sendable {
        /// A local ULID that names the workspace folder; not a secret.
        var workspaceID: String
        /// Enough to tell accounts apart in a report, not enough to identify the WorkOS user.
        var userIDSuffix: String
    }

    struct Module: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var releaseVersion: String
        var storageSchemaVersion: Int
        var enabled: Bool
        /// starting, ready, stopping, failed, or off.
        var health: String
        var failureCode: String?
        var storageBytes: Int64?
    }

    struct Shell: Codable, Equatable, Sendable {
        var migrations: [String]
        var databaseBytes: Int64
        /// The pre-migration backup's marker: none, migrating, migrated, or unreadable.
        var backupMarker: String
    }

    struct Migration: Codable, Equatable, Sendable {
        var moduleID: String
        var fromSchema: Int
        var toSchema: Int
        var state: String
        var errorCode: String?
        var startedAtMilliseconds: Int64
    }

    var schema = Self.schemaVersion
    var generatedAtMilliseconds: Int64
    var app: App
    var account: Account?
    var modules: [Module]
    var shell: Shell?
    var migrations: [Migration]
    /// Current problems as codes, such as "dev.fixture: startup_failed".
    var problems: [String]
    /// The latest warnings and errors from the diagnostic log (typed entries, no free text), newest first.
    var recentErrors: [DiagnosticLog.Entry] = []
    /// Set by export when entries were left out to stay under the size cap.
    var omittedEntries: Int?
}

/// One file for the share sheet, never larger than `cap`: the oldest log entries go first, then migration history, and a
/// report that still doesn't fit is refused (`TooLarge`).
nonisolated enum DiagnosticExport {
    static let cap = 512 * 1_024

    /// Even with every log entry and migration row dropped, the report didn't fit.
    struct TooLarge: Error {}

    static func encode(_ report: DiagnosticReport, cap: Int = cap) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var trimmed = report
        var data = try encoder.encode(trimmed)
        var omitted = 0
        while data.count > cap, !trimmed.recentErrors.isEmpty || !trimmed.migrations.isEmpty {
            // Drop a quarter (at least one) at a time: entries are newest first, so the oldest are at the end.
            if !trimmed.recentErrors.isEmpty {
                let drop = max(1, trimmed.recentErrors.count / 4)
                trimmed.recentErrors.removeLast(drop)
                omitted += drop
            } else {
                let drop = max(1, trimmed.migrations.count / 4)
                trimmed.migrations.removeLast(drop)
                omitted += drop
            }
            trimmed.omittedEntries = omitted
            data = try encoder.encode(trimmed)
        }
        guard data.count <= cap else { throw TooLarge() }
        return data
    }

    /// The one export file, replaced on every write and removed when Diagnostics closes, so exports never pile up.
    static func fileURL(in directory: URL = FileManager.default.temporaryDirectory) -> URL {
        directory.appendingPathComponent("diagnostics-export", isDirectory: true).appendingPathComponent("diagnostics.json")
    }

    static func write(_ report: DiagnosticReport, to directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let url = fileURL(in: directory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encode(report).write(to: url, options: .atomic)
        return url
    }

    static func remove(in directory: URL = FileManager.default.temporaryDirectory) {
        try? FileManager.default.removeItem(at: fileURL(in: directory))
    }
}

/// The modules as the host sees them right now.
nonisolated struct ModuleStatus: Equatable, Sendable {
    var descriptor: ModuleDescriptor
    var enabled: Bool
    var health: ModuleHealth?
}

/// The account's shell data the report needs, read through the workspace, never by the screen itself.
nonisolated protocol WorkspaceDiagnostics: Sendable {
    func storageBytes(for id: ModuleID) async -> Int64?
    func shellMigrations() async throws -> [String]
    func shellDatabaseBytes() -> Int64
    func backupMarker() -> String
    func moduleMigrations(limit: Int) async throws -> [DiagnosticReport.Migration]
}

/// Builds a report from its sources. Pure apart from them, so it is tested with fakes and with a real workspace.
nonisolated struct DiagnosticsCollector: Sendable {
    /// Migration history kept in a report; older rows stay in the database.
    static let migrationLimit = 100

    var app: DiagnosticReport.App
    var now: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }

    /// Recent log entries kept in a report.
    static let recentErrorLimit = 50

    func collect(modules: [ModuleStatus], account: AccountContext?, workspace: (any WorkspaceDiagnostics)?, log: DiagnosticLog? = nil) async -> DiagnosticReport {
        var reported: [DiagnosticReport.Module] = []
        var problems: [String] = []
        for status in modules {
            let (health, failure) = Self.describe(status.health, enabled: status.enabled)
            if let failure { problems.append("\(status.descriptor.id.rawValue): \(failure)") }
            reported.append(DiagnosticReport.Module(
                id: status.descriptor.id.rawValue,
                name: status.descriptor.displayName,
                releaseVersion: status.descriptor.releaseVersion,
                storageSchemaVersion: status.descriptor.storageSchemaVersion,
                enabled: status.enabled,
                health: health,
                failureCode: failure,
                storageBytes: await workspace?.storageBytes(for: status.descriptor.id)
            ))
        }
        var shell: DiagnosticReport.Shell?
        var migrations: [DiagnosticReport.Migration] = []
        if let workspace {
            // Size and backup marker first: on a damaged database they are the most useful facts, and they can't fail.
            var report = DiagnosticReport.Shell(migrations: [], databaseBytes: workspace.shellDatabaseBytes(), backupMarker: workspace.backupMarker())
            do { report.migrations = try await workspace.shellMigrations() } catch { problems.append("shell: migrations_unreadable") }
            shell = report
            do { migrations = try await workspace.moduleMigrations(limit: Self.migrationLimit) } catch { problems.append("shell: journal_unreadable") }
        }
        return DiagnosticReport(
            generatedAtMilliseconds: now(),
            app: app,
            account: account.map { DiagnosticReport.Account(workspaceID: $0.workspaceID, userIDSuffix: String($0.workosUserID.suffix(4))) },
            modules: reported,
            shell: shell,
            migrations: migrations,
            problems: problems,
            recentErrors: await log?.recent(minimumLevel: .warning, limit: Self.recentErrorLimit, workspaceID: account?.workspaceID) ?? []
        )
    }

    /// Health as a word and, when it failed, its code only.
    static func describe(_ health: ModuleHealth?, enabled: Bool) -> (String, String?) {
        switch health {
        case nil: (enabled ? "starting" : "off", nil)
        case .starting: ("starting", nil)
        case .ready: ("ready", nil)
        case .stopping(let failure): ("stopping", failure.code.rawValue)
        case .failed(let failure): ("failed", failure.code.rawValue)
        }
    }

    static var currentApp: DiagnosticReport.App {
        let info = Bundle.main.infoDictionary ?? [:]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return DiagnosticReport.App(
            version: info["CFBundleShortVersionString"] as? String ?? "?",
            build: info["CFBundleVersion"] as? String ?? "?",
            os: "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        )
    }
}

extension ModuleHost {
    /// Every module in this build, with its enabled state and health in the open workspace.
    var moduleStatuses: [ModuleStatus] {
        availableModules.map { ModuleStatus(descriptor: $0, enabled: isEnabled($0.id), health: health($0.id)) }
    }
}
