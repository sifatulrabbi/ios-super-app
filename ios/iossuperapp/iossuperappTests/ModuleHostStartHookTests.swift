import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

/// The app's module hook on a real host and a real diagnostic log: erasing an account cleans up every module's external
/// data and logs, by code only, the ones that didn't finish (ISA-33).
@MainActor struct ModuleHostStartHookTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private struct CleanupFailed: Error {}

    private func entry(_ id: String, cleanup: @escaping @Sendable (AccountContext) async throws -> Void) -> ModuleEntry {
        let descriptor = ModuleDescriptor(id: ModuleID(id), displayName: id, systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, settingsSchemaVersion: 1, enabledByDefault: true)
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

    @Test func eachProblemHasItsOwnCode() {
        #expect(DiagnosticLog.Code(ModuleHost.ExternalCleanupProblem.failed).rawValue == "external_cleanup_failed")
        #expect(DiagnosticLog.Code(ModuleHost.ExternalCleanupProblem.timedOut).rawValue == "external_cleanup_timed_out")
    }
}
