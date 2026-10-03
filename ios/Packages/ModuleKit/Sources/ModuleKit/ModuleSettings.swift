import Foundation
import Synchronization

/// A module's settings type: a Codable value with a default and a format version. The shell stores it per account and is
/// the only place the version lives: it is not repeated in `ModuleDescriptor`.
///
/// To change `Value`'s encoded shape:
/// 1. Bump `schemaVersion` by one (versions start at 1).
/// 2. Teach `migrate(from:payload:)` the step from the previous version.
///
/// The shell migrates the first time the settings are read after the update. It calls `migrate` once per step, oldest
/// first (stored 1, current 3: `migrate(from: 1, …)` then `migrate(from: 2, …)`), checks that the result decodes as
/// `Value`, and only then saves it, unless a newer save landed meanwhile, which then wins. If any step throws or the result
/// doesn't decode, the saved settings stay exactly as they were and the module's start fails with
/// `settings_migration_failed`. Settings saved by a newer build (a higher version) are never migrated down; they are
/// refused and left untouched.
public protocol ModuleSettingsDefinition: Sendable {
    associatedtype Value: Codable & Sendable & Equatable
    static var defaultValue: Value { get }
    /// The format version of `Value`'s encoding, starting at 1. Bump it whenever the encoded shape changes.
    static var schemaVersion: Int { get }
    /// One step: turns settings saved at `version` into the JSON encoding for `version + 1`. Pure and synchronous: it gets
    /// only the saved bytes. Throw when they can't be carried forward. The default throws, so a definition that bumps its
    /// version without a migration fails clearly instead of guessing.
    ///
    /// - It must be deterministic: the same bytes in give the same bytes out. It may run more than once for the same saved
    ///   row (two reads racing, or a read whose save lost to a concurrent `set`), and every result but one is thrown away.
    /// - `ModuleSettings.set` over older saved settings runs it too, in memory only, and refuses to save if it fails, so a
    ///   broken migration never lets a new value silently replace data it couldn't read.
    /// - The result is decoded as `Value` and saved re-encoded, so keys `Value` doesn't declare are dropped.
    static func migrate(from version: Int, payload: Data) throws -> Data
}

extension ModuleSettingsDefinition {
    public static func migrate(from version: Int, payload: Data) throws -> Data {
        throw ModuleSettingsError.migrationFailed(from: version, to: version + 1)
    }
}

public enum ModuleSettingsError: Error, Equatable {
    /// The saved settings use a format version this build can't migrate from: a newer one, or one below 1. They are left untouched.
    case schemaMismatch(stored: Int, expected: Int)
    /// The saved settings could not be decoded. They are left untouched.
    case unreadable
    /// Bringing older saved settings up to the current version failed: there is no migration, a step threw, or the result
    /// didn't decode. They are left untouched.
    case migrationFailed(from: Int, to: Int)
    /// The module's `ModuleSettingsDefinition.schemaVersion` is below 1, a programming error. Nothing is read or written.
    case invalidDefinitionVersion(Int)
}

/// The encoded form the shell persists. Modules never see this; they use `ModuleSettings`.
public struct StoredModuleSettings: Sendable, Equatable {
    public let schemaVersion: Int
    public let payload: Data

    public init(schemaVersion: Int, payload: Data) {
        self.schemaVersion = schemaVersion
        self.payload = payload
    }
}

/// Where the shell keeps one module's settings for the active account.
public protocol ModuleSettingsStorage: Sendable {
    func load() async throws -> StoredModuleSettings?
    func save(_ settings: StoredModuleSettings) async throws
    /// Saves `settings` only if the row still holds exactly `expected`, checked and written in one atomic step. Returns
    /// false, changing nothing, when the row holds anything else or is missing. Migration writes through this, so it never
    /// overwrites a save that landed after its read.
    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool
}

/// Typed, shell-owned settings for one module and one account.
public final class ModuleSettings: Sendable {
    /// How many times a read retries after losing its migration write to a concurrent save. Each loss means a newer save
    /// landed, which is normally already current, so the next read settles without writing.
    private static let migrationAttempts = 3

    private let storage: any ModuleSettingsStorage
    private let observers = Mutex<[UUID: @Sendable (StoredModuleSettings) -> Void]>([:])

    public init(storage: any ModuleSettingsStorage) {
        self.storage = storage
    }

    /// The last call `serially` started; the next one waits for it. Every read, `set`, and `update` goes through it, so
    /// they run one at a time per `ModuleSettings` object and each save's `changes` notice goes out before the next save.
    private let line = Mutex<Task<Void, Never>?>(nil)

    /// The saved value, or the default when nothing was saved yet. Older saved settings are migrated and saved in the
    /// current version first (see `ModuleSettingsDefinition`), and `changes` subscribers see the migrated value.
    public func value<D: ModuleSettingsDefinition>(_ definition: D.Type) async throws -> D.Value {
        try await serially { try await self.read(definition) }
    }

    /// Saves a new value and tells every `changes` subscriber. Refuses to replace saved settings it cannot read or migrate,
    /// whether they come from a newer build, fail to decode, or fail to migrate, so nothing a later fix could recover is lost.
    /// Older settings are migrated in memory only to prove they could be; the new value then replaces them.
    public func set<D: ModuleSettingsDefinition>(_ value: D.Value, for definition: D.Type) async throws {
        try await serially { try await self.write(value, for: definition) }
    }

    /// Reads the saved value (or the default), applies `change`, saves the result, and returns it, as one step: no other
    /// read, `set`, or `update` on this object runs in between, so two screens each changing one field never lose the
    /// other's change. Use it whenever a save starts from what is saved. Like `set`, it refuses settings it can't read or
    /// migrate, and then `change` never runs.
    @discardableResult
    public func update<D: ModuleSettingsDefinition>(_ definition: D.Type, _ change: @escaping @Sendable (inout D.Value) -> Void) async throws -> D.Value {
        try await serially {
            var value = try await self.read(definition)
            change(&value)
            try await self.write(value, for: definition)
            return value
        }
    }

    /// Runs `work` after every call started before it, then lets the next one go. A caller cancelled while it waits still
    /// has its call run to the end, so a save is never left half done.
    private func serially<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = line.withLock { last -> Task<T, any Error> in
            let previous = last
            let task = Task<T, any Error> {
                await previous?.value
                return try await work()
            }
            last = Task { _ = try? await task.value }
            return task
        }
        return try await task.value
    }

    private func read<D: ModuleSettingsDefinition>(_ definition: D.Type) async throws -> D.Value {
        try Self.checkDefinition(definition)
        for _ in 0..<Self.migrationAttempts {
            guard let stored = try await storage.load() else { return D.defaultValue }
            let resolved = try Self.resolve(definition, from: stored)
            guard let migrated = resolved.migrated else { return resolved.value }
            if try await storage.save(migrated, replacing: stored) {
                notify(migrated)
                return resolved.value
            }
            // Another save landed between the read and this write. Read again rather than overwrite it.
        }
        // Every migration write lost to a concurrent save. If what is saved now is already current (a `set` won), the
        // settings are fine and are returned as they are; only a row that still needs migrating is a failure.
        guard let stored = try await storage.load() else { return D.defaultValue }
        let resolved = try Self.resolve(definition, from: stored)
        guard resolved.migrated == nil else { throw ModuleSettingsError.migrationFailed(from: stored.schemaVersion, to: D.schemaVersion) }
        return resolved.value
    }

    private func write<D: ModuleSettingsDefinition>(_ value: D.Value, for definition: D.Type) async throws {
        try Self.checkDefinition(definition)
        if let existing = try await storage.load() {
            _ = try Self.resolve(definition, from: existing)
        }
        let stored = StoredModuleSettings(schemaVersion: D.schemaVersion, payload: try Self.encode(value))
        try await storage.save(stored)
        notify(stored)
    }

    /// Every value saved through this object after the stream was created, including a migrated value saved by a read.
    public func changes<D: ModuleSettingsDefinition>(_ definition: D.Type) -> AsyncStream<D.Value> {
        let (stream, continuation) = AsyncStream<D.Value>.makeStream()
        let key = UUID()
        observers.withLock {
            $0[key] = { stored in
                if let value = try? Self.resolve(definition, from: stored).value { continuation.yield(value) }
            }
        }
        continuation.onTermination = { [weak self] _ in
            _ = self?.observers.withLock { $0.removeValue(forKey: key) }
        }
        return stream
    }

    private func notify(_ stored: StoredModuleSettings) {
        for observer in observers.withLock({ Array($0.values) }) { observer(stored) }
    }

    /// Versions start at 1. The registry can't see a module's settings type, so this is checked on first use instead.
    private static func checkDefinition<D: ModuleSettingsDefinition>(_ definition: D.Type) throws {
        guard D.schemaVersion >= 1 else { throw ModuleSettingsError.invalidDefinitionVersion(D.schemaVersion) }
    }

    /// Decodes `stored`, migrating it in memory first when it is older. `migrated` is the row to save, or nil when `stored`
    /// is already current. Never writes.
    private static func resolve<D: ModuleSettingsDefinition>(_ definition: D.Type, from stored: StoredModuleSettings) throws -> (value: D.Value, migrated: StoredModuleSettings?) {
        if stored.schemaVersion == D.schemaVersion {
            guard let value = try? JSONDecoder().decode(D.Value.self, from: stored.payload) else { throw ModuleSettingsError.unreadable }
            return (value, nil)
        }
        guard stored.schemaVersion >= 1, stored.schemaVersion < D.schemaVersion else {
            throw ModuleSettingsError.schemaMismatch(stored: stored.schemaVersion, expected: D.schemaVersion)
        }
        let failure = ModuleSettingsError.migrationFailed(from: stored.schemaVersion, to: D.schemaVersion)
        var payload = stored.payload
        do {
            for version in stored.schemaVersion..<D.schemaVersion { payload = try D.migrate(from: version, payload: payload) }
        } catch {
            // The module's own error may hold settings contents, so only the versions are reported.
            throw failure
        }
        guard let value = try? JSONDecoder().decode(D.Value.self, from: payload) else { throw failure }
        // Saved re-encoded, exactly as `set` would save it, so the row holds only what `Value` keeps.
        return (value, StoredModuleSettings(schemaVersion: D.schemaVersion, payload: try encode(value)))
    }

    private static func encode<V: Encodable>(_ value: V) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}
