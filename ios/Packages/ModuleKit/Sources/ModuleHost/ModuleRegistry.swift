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
}
