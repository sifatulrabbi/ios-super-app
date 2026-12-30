import Foundation
import ModuleKit
import ModuleHost
import BrowserModule
import NotesModule
import TerminalModule
#if FIXTURE_MODULE
import FixtureModule
#endif

/// The modules compiled into this build. The Browser, Notes and the Terminal ship in every build. The fixture is present
/// only when `FIXTURE_MODULE` is set (Debug), so a Release build ships those three alone.
enum AppModules {
    /// Plain settings, built as the default argument of the nonisolated `entries(_:)`, so not main-actor state.
    nonisolated struct Options {
        #if FIXTURE_MODULE
        var fixtureStart: FixtureModule.StartScript.Behavior = .succeed
        /// The fixture keeps nothing outside its folder, so it has no cleanup; UI tests can give it one to drive the
        /// shell's handling of a failing cleanup (`-ui-test-fixture-cleanup`).
        var fixtureCleanup: (@Sendable (AccountContext) async throws -> Void)?
        #endif
    }

    /// The product modules every build ships, Release included. Keep this free of `#if`, so a test in any build proves
    /// what Release gets.
    nonisolated static func shippedEntries() -> [ModuleEntry] {
        [
            // The Browser's per-account WebKit store lives outside its storage root, so Clear Data and the account erase
            // remove it through its cleanup (ISA-74).
            ModuleEntry(descriptor: BrowserModule.descriptor, storageMigration: nil, cleanupExternalData: BrowserModule.cleanupExternalData) { BrowserModule(context: $0) },
            // Notes keeps everything under its storage root, so it has no external cleanup.
            ModuleEntry(descriptor: NotesModule.descriptor, storageMigration: NotesModule.storageMigration, cleanupExternalData: nil) { NotesModule(context: $0) },
            // The Terminal's access token is in the Keychain, so Clear Data and the account erase remove it through its cleanup.
            ModuleEntry(descriptor: TerminalModule.descriptor, storageMigration: nil, cleanupExternalData: TerminalModule.cleanupExternalData) { TerminalModule(context: $0) },
        ]
    }

    /// `shippedEntries()`, plus the fixture in Debug.
    nonisolated static func entries(_ options: Options = Options()) -> [ModuleEntry] {
        var entries = shippedEntries()
        #if FIXTURE_MODULE
        let script = FixtureModule.StartScript(options.fixtureStart)
        entries.append(ModuleEntry(descriptor: FixtureModule.descriptor, storageMigration: FixtureModule.storageMigration, cleanupExternalData: options.fixtureCleanup) { FixtureModule(context: $0, script: script) })
        #endif
        return entries
    }

    /// A broken registry is a build mistake, caught by `AppModulesTests` before it can ship.
    static func registry(_ options: Options = Options()) -> ModuleRegistry {
        do {
            return try ModuleRegistry(entries(options))
        } catch {
            fatalError("Invalid module registry: \(error)")
        }
    }
}

/// Connects the coordinator's post-unlock hook to the module host.
@MainActor struct ModuleHostStartHook: ModuleStartHook {
    let host: ModuleHost
    let rootURL: URL
    let log: DiagnosticLog
    /// Lets the UI-test composition wrap the real workspace; the app uses it as is.
    var adaptWorkspace: @MainActor (ShellModuleWorkspace) -> any ModuleWorkspace = { $0 }

    func startModules(accountID: String, workspaceID: String) async {
        await host.start(in: adaptWorkspace(ShellModuleWorkspace(rootURL: rootURL, accountID: accountID, workspaceID: workspaceID)))
    }

    func stopModules() async {
        await host.stopAll()
    }

    func accountSignedOut(workspaceID: String, erased: Bool) async {
        await host.systemNotifications.removeAll(withPrefix: SystemNotificationRequest.accountPrefix(workspaceID: workspaceID))
        if erased { await log.purge(workspaceID: workspaceID) }
    }

    /// Builds the account from its IDs alone, so it works for an account that isn't open. A cleanup that didn't finish is
    /// logged app-wide, with no workspace ID: the erased account's own entries are purged right after, and a line tied to
    /// it would be its data left behind. The module ID and code are all that's kept.
    func cleanUpExternalData(accountID: String, workspaceID: String) async {
        let problems = await host.cleanUpExternalData(for: AccountContext(workosUserID: accountID, workspaceID: workspaceID))
        for (moduleID, problem) in problems.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            await log.recordExternalCleanupProblem(problem, moduleID: moduleID, workspaceID: nil)
        }
    }
}

/// What the host reports as it happens, written to the app's diagnostic log as codes, so Diagnostics lists it under
/// Recent errors.
@MainActor enum ModuleHostDiagnostics {
    static func connect(_ host: ModuleHost, to log: DiagnosticLog) {
        // A failed start: its code only; its message may hold paths.
        // Posted, not written from a loose task, so an account erase's purge right after can't miss it.
        host.onModuleFailure = { id, failure, account in
            log.post { $0.record(.error, .module, DiagnosticLog.Code(failure.code), moduleID: id, workspaceID: account.workspaceID) }
        }
        // Clear Data's external cleanup didn't finish (ISA-68): logged like the erase's, but kept with its account,
        // which still exists. Clearing again retries it.
        host.onExternalCleanupProblem = { id, problem, account in
            log.post { $0.recordExternalCleanupProblem(problem, moduleID: id, workspaceID: account.workspaceID) }
        }
    }
}
