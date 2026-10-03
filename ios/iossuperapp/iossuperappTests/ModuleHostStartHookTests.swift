import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// The app's module hook on a real host and a real diagnostic log: erasing an account cleans up every module's external
/// data and logs, by code only, the ones that didn't finish (ISA-33). Clear Data's cleanup problems are logged the same
/// way through `ModuleHostDiagnostics` (ISA-68).
@MainActor struct ModuleHostStartHookTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private struct CleanupFailed: Error {}

    private func entry(_ id: String, cleanup: @escaping @Sendable (AccountContext) async throws -> Void) -> ModuleEntry {
        let descriptor = ModuleDescriptor(id: ModuleID(id), displayName: id, systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
        return ModuleEntry(descriptor: descriptor, cleanupExternalData: cleanup, make: { _ in fatalError("No instance is built to clean up") })
    }

    @Test func aThrowingCleanupIsLoggedByCodeAndTheOtherModulesStillCleanUp() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("isa33-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory.appendingPathComponent("log", isDirectory: true))
        let accounts = Mutex<[AccountContext]>([])
        let host = ModuleHost(registry: try ModuleRegistry([
            entry("dev.broken") { _ in throw CleanupFailed() },
            entry("dev.fine") { account in accounts.withLock { $0.append(account) } },
        ]))
        let hook = ModuleHostStartHook(host: host, rootURL: directory, log: log)

        await hook.cleanUpExternalData(accountID: "user_erased", workspaceID: Self.workspaceID)

        #expect(accounts.withLock { $0 } == [AccountContext(workosUserID: "user_erased", workspaceID: Self.workspaceID)])
        let entries = await log.recent(minimumLevel: .debug, limit: 10, workspaceID: nil)
        #expect(entries.map(\.code) == ["external_cleanup_failed"])
        #expect(entries.first?.moduleID == "dev.broken")
        #expect(entries.first?.workspaceID == nil, "App-wide, so it outlives the account's purge and names nothing of it")
    }

    /// Erasing purges the account's entries right after its cleanups; the failure line must survive that.
    @Test func theFailureLineSurvivesTheErasedAccountsLogPurge() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("isa33-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory.appendingPathComponent("log", isDirectory: true))
        let host = ModuleHost(registry: try ModuleRegistry([entry("dev.broken") { _ in throw CleanupFailed() }]))
        let hook = ModuleHostStartHook(host: host, rootURL: directory, log: log)

        await hook.cleanUpExternalData(accountID: "user_erased", workspaceID: Self.workspaceID)
        await hook.accountSignedOut(workspaceID: Self.workspaceID, erased: true)

        #expect(await log.recent(minimumLevel: .debug, limit: 10, workspaceID: nil).map(\.code) == ["external_cleanup_failed"])
    }

    /// A cleanup that outlasts the host's limit is logged as timed out, and the erase isn't held up by it.
    @Test func aHungCleanupIsLoggedAsTimedOut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("isa33-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DiagnosticLog(directory: directory.appendingPathComponent("log", isDirectory: true))
        let host = ModuleHost(
            registry: try ModuleRegistry([entry("dev.hung") { _ in try? await Task.sleep(for: .seconds(3_600)) }]),
            startupLimit: .milliseconds(1),
            sleep: { _ in }
        )
        let hook = ModuleHostStartHook(host: host, rootURL: directory, log: log)

        await hook.cleanUpExternalData(accountID: "user_erased", workspaceID: Self.workspaceID)

        let entries = await log.recent(minimumLevel: .debug, limit: 10, workspaceID: nil)
        #expect(entries.map(\.code) == ["external_cleanup_timed_out"])
        #expect(entries.first?.moduleID == "dev.hung")
    }

    /// ISA-68: Clear Data used to swallow a cleanup's error. On the real workspace with the app's wiring, a cleanup that
    /// throws is now logged like the erase's (same code, same level and category) but kept with the account, which
    /// still exists, and with nothing from the error. Clearing again succeeds and logs nothing more.
    @Test(.timeLimit(.minutes(1))) func clearDataLogsAFailedCleanupForItsAccountWithNothingFromTheErrorAndARetryLogsNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa68-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { Self.workspaceID })
        _ = try await setup.prepare(accountID: "user_server")
        try await setup.createPIN(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
        let logFolder = root.appendingPathComponent("Diagnostics", isDirectory: true)
        let log = DiagnosticLog(directory: logFolder)
        struct LeakyFailure: Error { let detail = "cookie=sk_live_do_not_log" }
        let runs = Mutex(0)
        // Off, so the host never builds an instance; Clear Data works on a module that is turned off.
        let descriptor = ModuleDescriptor(id: ModuleID("dev.leaky"), displayName: "Leaky", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: false)
        let host = ModuleHost(registry: try ModuleRegistry([ModuleEntry(descriptor: descriptor, cleanupExternalData: { _ in
            if runs.withLock({ $0 += 1; return $0 }) == 1 { throw LeakyFailure() }
        }, make: { _ in fatalError("No instance is built") })]))
        ModuleHostDiagnostics.connect(host, to: log)
        await host.start(in: ShellModuleWorkspace(rootURL: root, accountID: "user_server", workspaceID: Self.workspaceID))

        await #expect(throws: ModuleHost.ClearDataError.externalCleanupIncomplete(.failed)) { try await host.clearData(for: descriptor.id) }

        let entries = await entries(in: log, atLeast: 1)
        #expect(entries.count == 1)
        #expect(entries.first?.level == .warning)
        #expect(entries.first?.category == .module)
        #expect(entries.first?.code == "external_cleanup_failed")
        #expect(entries.first?.moduleID == "dev.leaky")
        #expect(entries.first?.workspaceID == Self.workspaceID, "Kept with the account, so its Diagnostics lists it")
        let raw = try String(contentsOf: logFolder.appendingPathComponent("log-0.jsonl"), encoding: .utf8)
        #expect(!raw.contains("sk_live_do_not_log") && !raw.contains("LeakyFailure"), "Nothing the error said reaches the log")
        let line = try #require(raw.split(separator: "\n").first)
        let keys = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]).keys
        #expect(Set(keys) == ["time", "level", "category", "code", "moduleID", "workspaceID"])

        try await host.clearData(for: descriptor.id)

        #expect(runs.withLock { $0 } == 2, "Clearing again ran the cleanup again")
        try await Task.sleep(for: .milliseconds(100))
        #expect(await log.recent(minimumLevel: .debug, limit: 10, workspaceID: Self.workspaceID).count == 1, "A cleanup that succeeds logs nothing")
    }

    /// The log is written from a task the host's report starts, so wait for it.
    private func entries(in log: DiagnosticLog, atLeast count: Int) async -> [DiagnosticLog.Entry] {
        for _ in 0..<500 {
            let entries = await log.recent(minimumLevel: .debug, limit: 10, workspaceID: Self.workspaceID)
            if entries.count >= count { return entries }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await log.recent(minimumLevel: .debug, limit: 10, workspaceID: Self.workspaceID)
    }

    @Test func eachProblemHasItsOwnCode() {
        #expect(DiagnosticLog.Code(ModuleHost.ExternalCleanupProblem.failed).rawValue == "external_cleanup_failed")
        #expect(DiagnosticLog.Code(ModuleHost.ExternalCleanupProblem.timedOut).rawValue == "external_cleanup_timed_out")
    }
}
