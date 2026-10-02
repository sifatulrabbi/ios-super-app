import Foundation
import Synchronization

/// A module's settings type: a Codable value with a default and a format version. The shell stores it per account.
public protocol ModuleSettingsDefinition: Sendable {
    associatedtype Value: Codable & Sendable & Equatable
    static var defaultValue: Value { get }
    /// Bump when `Value`'s encoded shape changes. Settings migration arrives with ISA-8; until then a mismatch fails instead of guessing.
    static var schemaVersion: Int { get }
}

public enum ModuleSettingsError: Error, Equatable {
    /// The saved settings use another format version. They are left untouched.
    case schemaMismatch(stored: Int, expected: Int)
    /// The saved settings could not be decoded. They are left untouched.
    case unreadable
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
}

/// Typed, shell-owned settings for one module and one account.
public final class ModuleSettings: Sendable {
    private let storage: any ModuleSettingsStorage
    private let observers = Mutex<[UUID: @Sendable (StoredModuleSettings) -> Void]>([:])

    public init(storage: any ModuleSettingsStorage) {
        self.storage = storage
    }

    /// The saved value, or the default when nothing was saved yet.
    public func value<D: ModuleSettingsDefinition>(_ definition: D.Type) async throws -> D.Value {
        guard let stored = try await storage.load() else { return D.defaultValue }
        return try Self.decode(definition, from: stored)
    }

    /// Saves a new value and tells every `changes` subscriber. Refuses to replace saved settings it cannot read, whether
    /// they use another format version or fail to decode, so nothing that a later migration could recover is lost.
    public func set<D: ModuleSettingsDefinition>(_ value: D.Value, for definition: D.Type) async throws {
        if let existing = try await storage.load() {
            _ = try Self.decode(definition, from: existing)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let stored = StoredModuleSettings(schemaVersion: D.schemaVersion, payload: try encoder.encode(value))
        try await storage.save(stored)
        for notify in observers.withLock({ Array($0.values) }) { notify(stored) }
    }

    /// Every value saved through this object after the stream was created.
    public func changes<D: ModuleSettingsDefinition>(_ definition: D.Type) -> AsyncStream<D.Value> {
        let (stream, continuation) = AsyncStream<D.Value>.makeStream()
        let key = UUID()
        observers.withLock {
            $0[key] = { stored in
                if let value = try? Self.decode(definition, from: stored) { continuation.yield(value) }
            }
        }
        continuation.onTermination = { [weak self] _ in
            _ = self?.observers.withLock { $0.removeValue(forKey: key) }
        }
        return stream
    }

    private static func decode<D: ModuleSettingsDefinition>(_ definition: D.Type, from stored: StoredModuleSettings) throws -> D.Value {
        guard stored.schemaVersion == D.schemaVersion else {
            throw ModuleSettingsError.schemaMismatch(stored: stored.schemaVersion, expected: D.schemaVersion)
        }
        guard let value = try? JSONDecoder().decode(D.Value.self, from: stored.payload) else { throw ModuleSettingsError.unreadable }
        return value
    }
}
