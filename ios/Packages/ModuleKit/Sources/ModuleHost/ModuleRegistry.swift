import Foundation
import ModuleKit

/// One compiled-in module: its descriptor plus how to build an instance from the context the shell prepares.
public struct ModuleEntry: Sendable {
    public let descriptor: ModuleDescriptor
    /// How to bring older private data up to `descriptor.storageSchemaVersion`. Without it, older data is reported, not migrated.
    public let storageMigration: ModuleStorageMigration?
    /// Removes anything the module keeps outside its storage root for this account (for example Keychain items or a
    /// per-account web data store). Called by Clear Data after the module's own folder and settings are gone; if it throws
    /// or passes the startup limit (where it is cancelled), the rest of the clear stands, and the shell logs it and tells
    /// the user that data stored elsewhere may remain and to clear again. Also called when the account is erased (`ModuleHost.cleanUpExternalData(for:)`), for every module whether
    /// enabled or not, before the account's folder goes: if the app dies partway, the account is still there and erasing
    /// it again runs every cleanup again. So it may run any number of times for the same account, after a failure or a
    /// cancellation of its own included: it must be idempotent, and must treat "already gone" as success. It gets only
    /// the account, so it must find its items from the account's IDs, not from the module's storage. It never runs while
    /// an instance of the module is running.
    public let cleanupExternalData: (@Sendable (AccountContext) async throws -> Void)?
    public let make: @Sendable (ModuleContext) -> any ShellModule

    public init(
        descriptor: ModuleDescriptor,
        storageMigration: ModuleStorageMigration? = nil,
        cleanupExternalData: (@Sendable (AccountContext) async throws -> Void)? = nil,
        make: @escaping @Sendable (ModuleContext) -> any ShellModule
    ) {
        self.descriptor = descriptor
        self.storageMigration = storageMigration
        self.cleanupExternalData = cleanupExternalData
        self.make = make
    }
}

/// The modules this build contains. Being in the registry is what "available" means; whether an account has a module enabled is stored per account.
public struct ModuleRegistry: Sendable {
    public enum Error: Swift.Error, Equatable {
        case invalidID(ModuleID)
        case duplicateID(ModuleID)
        case invalidSchemaVersion(ModuleID)
    }

    /// Sorted by display name, the order Home shows them in.
    public let entries: [ModuleEntry]

    public init(_ entries: [ModuleEntry]) throws {
        var seen = Set<ModuleID>()
        for entry in entries {
            let descriptor = entry.descriptor
            guard descriptor.id.isValid else { throw Error.invalidID(descriptor.id) }
            guard seen.insert(descriptor.id).inserted else { throw Error.duplicateID(descriptor.id) }
            guard descriptor.storageSchemaVersion >= 1 else { throw Error.invalidSchemaVersion(descriptor.id) }
        }
        self.entries = entries.sorted {
            let order = $0.descriptor.displayName.localizedStandardCompare($1.descriptor.displayName)
            return order == .orderedSame ? $0.descriptor.id.rawValue < $1.descriptor.id.rawValue : order == .orderedAscending
        }
    }

    public var descriptors: [ModuleDescriptor] { entries.map(\.descriptor) }
}

/// What the host needs from the unlocked workspace. The app implements it on top of the shell database and the file system.
public protocol ModuleWorkspace: Sendable {
    var account: AccountContext { get }
    /// Which of these modules the account has enabled.
    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID>
    /// Creates, if needed, and returns the module's private storage root. Throws a `ModuleFailure` to explain why storage can't be used.
    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL
    /// The account's shell-owned settings row for this module.
    func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage
    /// Saves the account's choice to enable or disable a module.
    func setEnabled(_ enabled: Bool, for id: ModuleID) async throws
    /// The account's persisted module sessions.
    var sessions: any ModuleSessionStore { get }
    /// Like `storageRoot(for:)`, but brings older data up to the current schema first, using `migration`.
    func prepareStorage(for descriptor: ModuleDescriptor, migration: ModuleStorageMigration?) async throws -> URL
    /// Called once the module has started on its storage, so a migration's old copy can finally be removed.
    func storageStarted(for descriptor: ModuleDescriptor) async
    /// Called when the app goes to the background normally while the module is running: its storage has been used for real.
    func storageConfirmed(for descriptor: ModuleDescriptor) async
    /// Removes the module's private data, settings, and sessions for this account only. The module is stopped first.
    func clearData(for descriptor: ModuleDescriptor) async throws
    /// The account's Notification Center, or nil when this workspace has none (modules then can't post).
    var notificationInbox: (any NotificationInbox)? { get }
}

extension ModuleWorkspace {
    public var notificationInbox: (any NotificationInbox)? { nil }

    /// Workspaces without migration support just hand out the current root.
    public func prepareStorage(for descriptor: ModuleDescriptor, migration: ModuleStorageMigration?) async throws -> URL {
        try await storageRoot(for: descriptor)
    }

    public func storageStarted(for descriptor: ModuleDescriptor) async {}

    public func storageConfirmed(for descriptor: ModuleDescriptor) async {}

    /// Workspaces that can't clear data refuse, rather than pretending to.
    public func clearData(for descriptor: ModuleDescriptor) async throws {
        throw ModuleFailure(.storageUnavailable, message: "This workspace can't clear module data")
    }
}

/// A module session as the shell stores it.
public struct ModuleSessionRecord: Hashable, Sendable, Identifiable {
    public let id: String
    public let moduleID: ModuleID
    public var activityTitle: String?
    public var lastActiveAtMilliseconds: Int64

    public init(id: String, moduleID: ModuleID, activityTitle: String?, lastActiveAtMilliseconds: Int64) {
        self.id = id
        self.moduleID = moduleID
        self.activityTitle = activityTitle
        self.lastActiveAtMilliseconds = lastActiveAtMilliseconds
    }
}

/// Where the shell keeps the account's module sessions. At most one session per module is open.
public protocol ModuleSessionStore: Sendable {
    func openSessions() async throws -> [ModuleSessionRecord]
    /// The module's open session, marked as just used, or a new one.
    func openOrReuse(for moduleID: ModuleID) async throws -> ModuleSessionRecord
    func close(_ sessionID: String) async throws
    func setActivityTitle(_ title: String?, for sessionID: String) async throws
}
