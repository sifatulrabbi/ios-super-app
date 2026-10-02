import Foundation
import ModuleKit
import ModuleHost
#if FIXTURE_MODULE
import FixtureModule
#endif

/// The modules compiled into this build. The fixture is present only when `FIXTURE_MODULE` is set (Debug), so a Release build ships none.
enum AppModules {
    struct Options {
        #if FIXTURE_MODULE
        var fixtureStart: FixtureModule.StartScript.Behavior = .succeed
        #endif
    }

    nonisolated static func entries(_ options: Options = Options()) -> [ModuleEntry] {
        var entries: [ModuleEntry] = []
        #if FIXTURE_MODULE
        let script = FixtureModule.StartScript(options.fixtureStart)
        entries.append(ModuleEntry(descriptor: FixtureModule.descriptor, storageMigration: FixtureModule.storageMigration) { FixtureModule(context: $0, script: script) })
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
            await log.record(.warning, .module, DiagnosticLog.Code(problem), moduleID: moduleID)
        }
    }
}
