import Foundation
import ModuleKit

/// One compiled-in module: its descriptor plus how to build an instance from the context the shell prepares.
public struct ModuleEntry: Sendable {
    public let descriptor: ModuleDescriptor
    public let make: @Sendable (ModuleContext) -> any ShellModule

    public init(descriptor: ModuleDescriptor, make: @escaping @Sendable (ModuleContext) -> any ShellModule) {
        self.descriptor = descriptor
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
            guard descriptor.storageSchemaVersion >= 1, descriptor.settingsSchemaVersion >= 1 else { throw Error.invalidSchemaVersion(descriptor.id) }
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
