import Foundation
import SwiftUI

/// A module's permanent identity. It names the module's storage folder and its rows in the shell database, so it never changes and is never reused.
/// Format: lowercase dotted segments, each starting with a letter, such as `dev.fixture`.
public struct ModuleID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) { self.rawValue = rawValue }

    public var isValid: Bool {
        rawValue.wholeMatch(of: /[a-z][a-z0-9]*(\.[a-z][a-z0-9-]*)+/) != nil
    }

    public var description: String { rawValue }
}

/// Everything the shell needs to know about a module before building it.
public struct ModuleDescriptor: Hashable, Sendable {
    public let id: ModuleID
    public let displayName: String
    /// SF Symbol name for the Home tile.
    public let systemImage: String
    /// Code version. A new release version alone never moves the module to a new data folder.
    public let releaseVersion: String
    /// Version of the module's private data format. The storage root is `data-v<storageSchemaVersion>`.
    public let storageSchemaVersion: Int
    // The settings format version lives only on the module's `ModuleSettingsDefinition.schemaVersion`.
    /// Whether an account with no saved choice for this module has it enabled.
    public let enabledByDefault: Bool

    public init(id: ModuleID, displayName: String, systemImage: String, releaseVersion: String, storageSchemaVersion: Int, enabledByDefault: Bool) {
        self.id = id
        self.displayName = displayName
        self.systemImage = systemImage
        self.releaseVersion = releaseVersion
        self.storageSchemaVersion = storageSchemaVersion
        self.enabledByDefault = enabledByDefault
    }
}

/// A first-party module compiled into the app. The shell builds one instance per startup attempt, after PIN unlock only.
public protocol ShellModule: AnyObject, Sendable {
    /// Prepares private storage and anything the module needs before use. The shell cancels the task after the startup limit,
    /// so long work must check for cancellation. Retry is held back until this returns.
    func start() async throws
    /// Releases resources. Called after a failed or timed-out start, and when the shell stops all modules.
    func stop() async
    /// The module's screen for one session, shown when the user opens its Home tile or its entry in Recents.
    /// Called only after `start()` succeeded, and again each time the shell builds the screen anew, which every PIN lock does, so hand the view a model the instance holds (see `SessionScreenModel`), never a new one. Saved session state is the module's own, kept under its storage root by session ID.
    @MainActor func makeRootView(session: ModuleSession) -> AnyView
}

/// One visible session of a module. Its ID is stable across restarts; V1 has at most one open session per module.
public struct ModuleSession: Hashable, Sendable {
    public let id: String
    /// Where to start inside the module, when the screen was opened at a destination (a notification tap, the module's own
    /// `ShellInteraction.open(destination:)`) and the module accepted it.
    public let destination: String?
    /// Which opening of the screen this is. The shell counts every open (a Home tile, Recents, a route, the module's own
    /// `ShellInteraction.open`), and a rebuild of the same opening (every PIN lock) keeps the number. A screen that
    /// follows its destination does so once per opening: a lock's rebuild doesn't drag the user back to where the screen
    /// started, and a new route, even to the same destination, is a new opening and shows it again.
    public let opening: Int

    public init(id: String, destination: String? = nil, opening: Int = 0) {
        self.id = id
        self.destination = destination
        self.opening = opening
    }
}

/// Adopted by a module whose notifications carry destinations. The shell asks before opening one, so a stale destination
/// (an item since deleted, say) opens the module's root instead. A module without it always opens at its root.
public protocol ShellModuleRouting {
    @MainActor func accepts(destination: String) -> Bool
}

/// How a module moves its private data from an older storage schema to the current one. The shell runs the steps on a copy
/// of the data, validates the result, and only then switches to it; the original stays until the module has started on the copy.
public struct ModuleStorageMigration: Sendable {
    /// The oldest `data-v<N>` this build can still migrate from. Older data is reported, never deleted.
    public let oldestSupportedVersion: Int
    /// One step, from `version` to `version + 1`, editing the files in `directory` in place.
    public let migrate: @Sendable (_ version: Int, _ directory: URL) async throws -> Void
    /// Throws unless `directory` holds usable data in the current format. It should really open the module's store.
    public let validate: @Sendable (_ directory: URL) async throws -> Void

    public init(
        oldestSupportedVersion: Int,
        migrate: @escaping @Sendable (_ version: Int, _ directory: URL) async throws -> Void,
        validate: @escaping @Sendable (_ directory: URL) async throws -> Void
    ) {
        self.oldestSupportedVersion = oldestSupportedVersion
        self.migrate = migrate
        self.validate = validate
    }
}

/// Adopted by a module that reacts to the app leaving or returning to the screen, to memory pressure, or to one of its
/// sessions closing. Optional, and each hook defaults to doing nothing, so a module implements only the ones it needs.
///
/// The shell calls a hook only on a running instance (its `start()` succeeded and no stop was asked for), in the module's
/// own lane, so a hook never runs at the same time as that module's `start()`, `stop()`, or another hook. Like `stop()`, the
/// hooks are nonisolated `async` and run off the main thread. Each must be quick: after a few seconds the shell cancels it
/// and stops waiting, and a hook that ignores the cancellation keeps the module's next stop waiting behind it. Make them
/// idempotent and don't count on pairs: hooks may arrive back to back (two memory warnings), and an instance that became
/// ready while the app was away hears a foreground with no background before it. They fire while the shell's PIN lock is up too: the lock hides the screen, but modules keep running.
public protocol ShellModuleLifecycle: Sendable {
    /// The app left the screen. Save anything not yet saved; iOS may suspend or end the app at any moment after this.
    func appDidEnterBackground() async
    /// The app came back to the screen after being in the background. Refresh what may have gone stale while away.
    func appWillEnterForeground() async
    /// iOS is short of memory. Drop caches and anything you can rebuild, such as offscreen views' data.
    func didReceiveMemoryWarning() async
    /// The shell closed this session (from Recents, or by replacing it with a new one). Let go of what you hold in memory
    /// for it, usually with `SessionScreenModel.close(sessionID:)`. An ID you hold nothing for is a no-op. This is an
    /// in-memory release signal, not a guaranteed delivery: a close while the module is starting, stopping, failed, or
    /// turned off is never told (`stop()` or a fresh instance covers memory), so never use it to clean up files.
    func sessionDidClose(_ sessionID: String) async
}

public extension ShellModuleLifecycle {
    func appDidEnterBackground() async {}
    func appWillEnterForeground() async {}
    func didReceiveMemoryWarning() async {}
    func sessionDidClose(_ sessionID: String) async {}
}

/// A module that shows its own settings in the shell's central Settings screen. Optional; the values themselves still live
/// in `ModuleContext.settings`.
public protocol ShellModuleSettingsUI {
    @MainActor func makeSettingsView() -> AnyView
}

/// Who the module is working for. Holds identifiers only: never auth tokens or anything that proves identity.
public struct AccountContext: Hashable, Sendable {
    public let workosUserID: String
    public let workspaceID: String

    public init(workosUserID: String, workspaceID: String) {
        self.workosUserID = workosUserID
        self.workspaceID = workspaceID
    }
}

/// The module's private folder inside the active workspace. The shell creates it; the module picks its own file formats inside it.
public struct ModuleStorage: Hashable, Sendable {
    public let rootURL: URL

    public init(rootURL: URL) { self.rootURL = rootURL }
}

/// The services the shell hands a module. A module gets nothing else from the shell.
public struct ModuleContext: Sendable {
    public let moduleID: ModuleID
    public let account: AccountContext
    public let storage: ModuleStorage
    public let logger: ModuleLogger
    /// Typed settings the shell stores for this account.
    public let settings: ModuleSettings
    /// Typed calls to and from other modules. Registrations last for this run of the module only.
    public let capabilities: any CapabilityBus
    public let shell: ShellInteraction
    public let notifications: any ModuleNotificationService
    public let permissions: any ModulePermissionService

    public init(
        moduleID: ModuleID,
        account: AccountContext,
        storage: ModuleStorage,
        logger: ModuleLogger,
        settings: ModuleSettings,
        capabilities: any CapabilityBus,
        shell: ShellInteraction,
        notifications: any ModuleNotificationService,
        permissions: any ModulePermissionService
    ) {
        self.moduleID = moduleID
        self.account = account
        self.storage = storage
        self.logger = logger
        self.settings = settings
        self.capabilities = capabilities
        self.shell = shell
        self.notifications = notifications
        self.permissions = permissions
    }
}
