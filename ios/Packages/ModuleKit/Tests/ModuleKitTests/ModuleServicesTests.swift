import Foundation
import Synchronization
import Testing
import ModuleKit
@testable import ModuleHost

/// In-memory stand-in for the shell's `module_settings` row.
final class MemorySettingsStorage: ModuleSettingsStorage {
    private let stored: Mutex<StoredModuleSettings?>
    init(_ initial: StoredModuleSettings? = nil) { stored = Mutex(initial) }
    var current: StoredModuleSettings? { stored.withLock { $0 } }
    func load() async throws -> StoredModuleSettings? { stored.withLock { $0 } }
    func save(_ settings: StoredModuleSettings) async throws { stored.withLock { $0 = settings } }
    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool {
        stored.withLock {
            guard $0 == expected else { return false }
            $0 = settings
            return true
        }
    }
}

/// Lets another writer save right before the guarded migration write lands, the race that write must survive.
final class RacingSettingsStorage: ModuleSettingsStorage {
    let base: MemorySettingsStorage
    private let competing: Mutex<StoredModuleSettings?>
    init(_ initial: StoredModuleSettings, competing: StoredModuleSettings) {
        base = MemorySettingsStorage(initial)
        self.competing = Mutex(competing)
    }
    func load() async throws -> StoredModuleSettings? { try await base.load() }
    func save(_ settings: StoredModuleSettings) async throws { try await base.save(settings) }
    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool {
        if let other = competing.withLock({ value in defer { value = nil }; return value }) { try await base.save(other) }
        return try await base.save(settings, replacing: expected)
    }
}

/// Every guarded write loses, as if another writer always got there first, so the retry bound is what ends the read.
/// With `afterThreeLosses`, loads return that row once three guarded writes have lost: a concurrent `set` won.
final class AlwaysLosingSettingsStorage: ModuleSettingsStorage {
    private let stored: StoredModuleSettings
    private let afterThreeLosses: StoredModuleSettings?
    let guardedSaves = Mutex(0)
    init(_ stored: StoredModuleSettings, afterThreeLosses: StoredModuleSettings? = nil) {
        self.stored = stored
        self.afterThreeLosses = afterThreeLosses
    }
    func load() async throws -> StoredModuleSettings? {
        guardedSaves.withLock { $0 } >= 3 ? (afterThreeLosses ?? stored) : stored
    }
    func save(_ settings: StoredModuleSettings) async throws { Issue.record("unexpected plain save") }
    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool {
        guardedSaves.withLock { $0 += 1 }
        return false
    }
}

/// Gives up the thread inside every call, so two read-change-save sequences, or two saves and their notifications,
/// would interleave if nothing put them in order.
final class YieldingSettingsStorage: ModuleSettingsStorage {
    let base = MemorySettingsStorage()
    private func pause() async { for _ in 0..<3 { await Task.yield() } }
    func load() async throws -> StoredModuleSettings? {
        await pause()
        return try await base.load()
    }
    func save(_ settings: StoredModuleSettings) async throws {
        await pause()
        try await base.save(settings)
        await pause()
    }
    func save(_ settings: StoredModuleSettings, replacing expected: StoredModuleSettings) async throws -> Bool {
        await pause()
        return try await base.save(settings, replacing: expected)
    }
}

/// Many independent fields in one value, so each concurrent update changes a different one.
enum FlagsSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable { var flags: [String: Int] }
    static let defaultValue = Value(flags: [:])
    static let schemaVersion = 1
}

enum StepSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable { var step: Int }
    static let defaultValue = Value(step: 1)
    static let schemaVersion = 1
}

/// Version 3 of a settings type: v1 stored `{"step":n}`, v2 renamed it to `stride`, v3 added `label`.
enum StrideSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable { var stride: Int; var label: String }
    static let defaultValue = Value(stride: 1, label: "default")
    static let schemaVersion = 3

    static func migrate(from version: Int, payload: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else { throw ModuleSettingsError.unreadable }
        switch version {
        case 1: object["stride"] = object.removeValue(forKey: "step")
        case 2: object["label"] = "migrated"
        default: throw ModuleSettingsError.migrationFailed(from: version, to: version + 1)
        }
        return try JSONSerialization.data(withJSONObject: object)
    }
}

/// Version 2 whose migration always throws.
enum BrokenMigrationSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable { var step: Int }
    static let defaultValue = Value(step: 1)
    static let schemaVersion = 2
    struct Boom: Error {}
    static func migrate(from version: Int, payload: Data) throws -> Data { throw Boom() }
}

/// Version 2 whose migration returns something that does not decode as `Value`.
enum WrongShapeMigrationSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable { var step: Int }
    static let defaultValue = Value(step: 1)
    static let schemaVersion = 2
    static func migrate(from version: Int, payload: Data) throws -> Data { Data(#"{"nope":true}"#.utf8) }
}

/// A definition with an invalid version: versions start at 1.
enum VersionZeroSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable { var step: Int }
    static let defaultValue = Value(step: 1)
    static let schemaVersion = 0
}

/// Version 2 that never wrote a migration, so it relies on the default.
enum UnmigratedSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable { var step: Int }
    static let defaultValue = Value(step: 1)
    static let schemaVersion = 2
}

struct ModuleSettingsTests {
    @Test func returnsTheDefaultUntilAValueIsSaved() async throws {
        let settings = ModuleSettings(storage: MemorySettingsStorage())
        #expect(try await settings.value(StepSettings.self) == StepSettings.Value(step: 1))
    }

    @Test func savesAndReadsBackATypedValue() async throws {
        let storage = MemorySettingsStorage()
        try await ModuleSettings(storage: storage).set(.init(step: 10), for: StepSettings.self)

        #expect(try await ModuleSettings(storage: storage).value(StepSettings.self) == .init(step: 10))
        #expect(storage.current == StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":10}"#.utf8)))
    }

    @Test func subscribersSeeEachSavedValue() async throws {
        let settings = ModuleSettings(storage: MemorySettingsStorage())
        var changes = settings.changes(StepSettings.self).makeAsyncIterator()

        try await settings.set(.init(step: 10), for: StepSettings.self)
        try await settings.set(.init(step: 5), for: StepSettings.self)

        #expect(await changes.next() == .init(step: 10))
        #expect(await changes.next() == .init(step: 5))
    }

    /// ISA-71 review: two screens each ran read-change-save on their own, so a quick second change could read before the
    /// first saved and drop it. `update` runs them one at a time per `ModuleSettings`, and tells subscribers in save order.
    @Test(.timeLimit(.minutes(1))) func concurrentUpdatesToDifferentFieldsAreAllKeptAndNotifiedInSaveOrder() async throws {
        let storage = YieldingSettingsStorage()
        let settings = ModuleSettings(storage: storage)
        var changes = settings.changes(FlagsSettings.self).makeAsyncIterator()
        let count = 40

        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<count {
                group.addTask { _ = try await settings.update(FlagsSettings.self) { $0.flags["f\(index)"] = index } }
            }
            try await group.waitForAll()
        }

        let saved = try await settings.value(FlagsSettings.self)
        #expect(saved.flags == Dictionary(uniqueKeysWithValues: (0..<count).map { ("f\($0)", $0) }), "No update was lost")
        var seen: [FlagsSettings.Value] = []
        for _ in 0..<count { if let value = await changes.next() { seen.append(value) } }
        #expect(seen.map(\.flags.count) == Array(1...count), "Each save is heard once, in the order it was saved")
        #expect(seen.last == saved, "Subscribers end on the saved value")
    }

    /// Plain `set`s go through the same line, so the last value heard is the one saved.
    @Test(.timeLimit(.minutes(1))) func concurrentSetsAreHeardInSaveOrder() async throws {
        let storage = YieldingSettingsStorage()
        let settings = ModuleSettings(storage: storage)
        var changes = settings.changes(StepSettings.self).makeAsyncIterator()
        let count = 40

        try await withThrowingTaskGroup(of: Void.self) { group in
            for step in 0..<count { group.addTask { try await settings.set(.init(step: step), for: StepSettings.self) } }
            try await group.waitForAll()
        }

        var last: StepSettings.Value?
        for _ in 0..<count { last = await changes.next() }
        #expect(last == (try await settings.value(StepSettings.self)))
    }

    @Test(.timeLimit(.minutes(1))) func updateReturnsWhatItSavedAndStartsFromTheDefault() async throws {
        let storage = MemorySettingsStorage()
        let settings = ModuleSettings(storage: storage)

        let saved = try await settings.update(StepSettings.self) { $0.step += 4 }

        #expect(saved == .init(step: 5))
        #expect(storage.current == StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":5}"#.utf8)))
    }

    /// Like `set`, `update` never replaces settings it can't read, and its change never runs on them.
    @Test(.timeLimit(.minutes(1))) func updateRefusesSettingsItCannotRead() async throws {
        let newer = StoredModuleSettings(schemaVersion: 2, payload: Data(#"{"stride":3}"#.utf8))
        let storage = MemorySettingsStorage(newer)
        let ran = Mutex(false)

        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: 2, expected: 1)) {
            try await ModuleSettings(storage: storage).update(StepSettings.self) { _ in ran.withLock { $0 = true } }
        }

        #expect(storage.current == newer)
        #expect(!ran.withLock { $0 })
    }

    @Test func settingsSavedInAnotherFormatAreNeitherReadNorOverwritten() async throws {
        let old = StoredModuleSettings(schemaVersion: 2, payload: Data(#"{"stride":3}"#.utf8))
        let storage = MemorySettingsStorage(old)
        let settings = ModuleSettings(storage: storage)

        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: 2, expected: 1)) { try await settings.value(StepSettings.self) }
        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: 2, expected: 1)) { try await settings.set(.init(step: 1), for: StepSettings.self) }
        #expect(storage.current == old)
    }

    @Test func undecodableSettingsFailClearlyAndAreNotOverwritten() async throws {
        let garbled = StoredModuleSettings(schemaVersion: 1, payload: Data("nope".utf8))
        let storage = MemorySettingsStorage(garbled)
        let settings = ModuleSettings(storage: storage)

        await #expect(throws: ModuleSettingsError.unreadable) { try await settings.value(StepSettings.self) }
        await #expect(throws: ModuleSettingsError.unreadable) { try await settings.set(.init(step: 2), for: StepSettings.self) }
        #expect(storage.current == garbled)
    }
}

struct ModuleSettingsMigrationTests {
    private let v1 = StoredModuleSettings(schemaVersion: 1, payload: Data(#"{"step":4}"#.utf8))

    @Test func olderSettingsMigrateOneStepAtATimeAndThePersistedRowMovesToTheCurrentVersion() async throws {
        let storage = MemorySettingsStorage(v1)

        #expect(try await ModuleSettings(storage: storage).value(StrideSettings.self) == .init(stride: 4, label: "migrated"))
        #expect(storage.current == StoredModuleSettings(schemaVersion: 3, payload: Data(#"{"label":"migrated","stride":4}"#.utf8)))
    }

    @Test func subscribersSeeTheMigratedValue() async throws {
        let settings = ModuleSettings(storage: MemorySettingsStorage(v1))
        var changes = settings.changes(StrideSettings.self).makeAsyncIterator()

        _ = try await settings.value(StrideSettings.self)

        #expect(await changes.next() == .init(stride: 4, label: "migrated"))
    }

    @Test func aMigrationThatThrowsFailsDistinctlyAndLeavesTheRowUntouched() async throws {
        let storage = MemorySettingsStorage(v1)
        let settings = ModuleSettings(storage: storage)

        await #expect(throws: ModuleSettingsError.migrationFailed(from: 1, to: 2)) { try await settings.value(BrokenMigrationSettings.self) }
        await #expect(throws: ModuleSettingsError.migrationFailed(from: 1, to: 2)) { try await settings.set(.init(step: 9), for: BrokenMigrationSettings.self) }
        #expect(storage.current == v1)
    }

    @Test func aMigrationResultThatDoesNotDecodeIsRejectedAndNothingIsWritten() async throws {
        let storage = MemorySettingsStorage(v1)

        await #expect(throws: ModuleSettingsError.migrationFailed(from: 1, to: 2)) { try await ModuleSettings(storage: storage).value(WrongShapeMigrationSettings.self) }
        #expect(storage.current == v1)
    }

    @Test func aDefinitionWithoutAMigrationKeepsFailingButReportsAMigrationFailure() async throws {
        let storage = MemorySettingsStorage(v1)

        await #expect(throws: ModuleSettingsError.migrationFailed(from: 1, to: 2)) { try await ModuleSettings(storage: storage).value(UnmigratedSettings.self) }
        #expect(storage.current == v1)
    }

    @Test func settingsFromANewerBuildAreStillRefusedAndNeverMigratedDown() async throws {
        let newer = StoredModuleSettings(schemaVersion: 4, payload: Data(#"{"stride":2,"label":"x","extra":1}"#.utf8))
        let storage = MemorySettingsStorage(newer)

        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: 4, expected: 3)) { try await ModuleSettings(storage: storage).value(StrideSettings.self) }
        #expect(storage.current == newer)
    }

    @Test func aWriteThatLandsDuringTheMigrationWinsAndIsNotOverwritten() async throws {
        let userChoice = StoredModuleSettings(schemaVersion: 3, payload: Data(#"{"label":"mine","stride":7}"#.utf8))
        let storage = RacingSettingsStorage(v1, competing: userChoice)

        #expect(try await ModuleSettings(storage: storage).value(StrideSettings.self) == .init(stride: 7, label: "mine"))
        #expect(storage.base.current == userChoice)
    }

    @Test func aReadThatKeepsLosingItsMigrationWriteGivesUpAfterThreeTriesWithoutWriting() async throws {
        let storage = AlwaysLosingSettingsStorage(v1)

        await #expect(throws: ModuleSettingsError.migrationFailed(from: 1, to: 3)) { try await ModuleSettings(storage: storage).value(StrideSettings.self) }
        #expect(storage.guardedSaves.withLock { $0 } == 3)
        #expect(try await storage.load() == v1)
    }

    @Test func afterThreeLostWritesAlreadyCurrentSettingsAreReturnedInsteadOfFailing() async throws {
        let userChoice = StoredModuleSettings(schemaVersion: 3, payload: Data(#"{"label":"mine","stride":7}"#.utf8))
        let storage = AlwaysLosingSettingsStorage(v1, afterThreeLosses: userChoice)

        #expect(try await ModuleSettings(storage: storage).value(StrideSettings.self) == .init(stride: 7, label: "mine"))
        #expect(storage.guardedSaves.withLock { $0 } == 3)
    }

    @Test(arguments: [0, -1]) func aStoredVersionBelowOneIsRefusedAndLeftUntouched(version: Int) async throws {
        let bogus = StoredModuleSettings(schemaVersion: version, payload: Data(#"{"stride":2,"label":"x"}"#.utf8))
        let storage = MemorySettingsStorage(bogus)
        let settings = ModuleSettings(storage: storage)

        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: version, expected: 3)) { try await settings.value(StrideSettings.self) }
        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: version, expected: 3)) { try await settings.set(.init(stride: 1, label: "y"), for: StrideSettings.self) }
        #expect(storage.current == bogus)
    }

    @Test func aDefinitionWhoseVersionIsBelowOneIsRejectedBeforeAnyReadOrWrite() async throws {
        let storage = MemorySettingsStorage()
        let settings = ModuleSettings(storage: storage)

        await #expect(throws: ModuleSettingsError.invalidDefinitionVersion(0)) { try await settings.value(VersionZeroSettings.self) }
        await #expect(throws: ModuleSettingsError.invalidDefinitionVersion(0)) { try await settings.set(.init(step: 2), for: VersionZeroSettings.self) }
        #expect(storage.current == nil)
    }

    @Test func savingOverMigratableOlderSettingsReplacesThem() async throws {
        let storage = MemorySettingsStorage(v1)

        try await ModuleSettings(storage: storage).set(.init(stride: 2, label: "new"), for: StrideSettings.self)

        #expect(storage.current == StoredModuleSettings(schemaVersion: 3, payload: Data(#"{"label":"new","stride":2}"#.utf8)))
    }

    @Test func aSettledRowIsReadWithoutAnotherWrite() async throws {
        let current = StoredModuleSettings(schemaVersion: 3, payload: Data(#"{"label":"a","stride":1}"#.utf8))
        let storage = RacingSettingsStorage(current, competing: StoredModuleSettings(schemaVersion: 3, payload: Data(#"{"label":"b","stride":2}"#.utf8)))

        // No migration is needed, so the guarded write (which would let the competing value in) is never called.
        #expect(try await ModuleSettings(storage: storage).value(StrideSettings.self) == .init(stride: 1, label: "a"))
        #expect(storage.base.current == current)
    }
}

enum Echo: ModuleAction {
    typealias Input = String
    typealias Output = String
    static let id = CapabilityID("test.echo")
}

/// Same ID as `Echo` but different types, like a caller compiled against an old contract.
enum WrongEcho: ModuleAction {
    typealias Input = Int
    typealias Output = Int
    static let id = CapabilityID("test.echo")
}

enum OtherEcho: ModuleAction {
    typealias Input = String
    typealias Output = String
    static let id = CapabilityID("test.other-echo")
}

struct CapabilityRouterTests {
    let a = ModuleID("dev.a"), b = ModuleID("dev.b")

    private func bus(_ router: CapabilityRouter, _ run: ModuleRun) -> RunCapabilityBus { RunCapabilityBus(router: router, run: run) }

    @Test func routesATypedCallToItsProvider() async throws {
        let router = CapabilityRouter()
        try await bus(router, ModuleRun(moduleID: a)).register(Echo.self) { "echo: \($0)" }

        #expect(try await bus(router, ModuleRun(moduleID: b)).perform(Echo.self, input: "hi") == "echo: hi")
    }

    @Test func aMissingProviderFailsAtOnce() async throws {
        await #expect(throws: CapabilityError.unavailable(Echo.id)) {
            try await bus(CapabilityRouter(), ModuleRun(moduleID: b)).perform(Echo.self, input: "hi")
        }
    }

    @Test func aSecondProviderForTheSameCapabilityConflicts() async throws {
        let router = CapabilityRouter()
        try await bus(router, ModuleRun(moduleID: a)).register(Echo.self) { $0 }

        await #expect(throws: CapabilityError.conflict(Echo.id)) {
            try await bus(router, ModuleRun(moduleID: b)).register(Echo.self) { $0 }
        }
    }

    @Test func closingARunRemovesItsCapabilitiesAndItCannotRegisterAgain() async throws {
        let router = CapabilityRouter()
        let run = ModuleRun(moduleID: a)
        try await bus(router, run).register(Echo.self) { $0 }

        await router.close(run)

        #expect(await router.registeredIDs().isEmpty)
        #expect(run.isClosed)
        await #expect(throws: CapabilityError.registrationClosed) { try await bus(router, run).register(Echo.self) { $0 } }
    }

    @Test func closingOneRunLeavesAnotherRunsCapabilities() async throws {
        let router = CapabilityRouter()
        let first = ModuleRun(moduleID: a), second = ModuleRun(moduleID: b)
        try await bus(router, first).register(Echo.self) { $0 }
        try await bus(router, second).register(OtherEcho.self) { $0 }

        await router.close(first)

        #expect(await router.registeredIDs() == [OtherEcho.id])
    }

    @Test func aNewRunRegistersTheSameCapabilityAfterTheOldOneCloses() async throws {
        let router = CapabilityRouter()
        let old = ModuleRun(moduleID: a)
        try await bus(router, old).register(Echo.self) { _ in "first" }
        await router.close(old)

        try await bus(router, ModuleRun(moduleID: a)).register(Echo.self) { _ in "second" }
        #expect(try await bus(router, ModuleRun(moduleID: b)).perform(Echo.self, input: "") == "second")
    }

    @Test func aContractMismatchIsReportedInsteadOfCrashing() async throws {
        let router = CapabilityRouter()
        try await bus(router, ModuleRun(moduleID: a)).register(Echo.self) { $0 }

        await #expect(throws: CapabilityError.contractMismatch(Echo.id)) {
            try await bus(router, ModuleRun(moduleID: b)).perform(WrongEcho.self, input: 3)
        }
    }

    @Test func withoutAnInboxOrIOSDeliveryTheServicesSaySoInsteadOfPretending() async throws {
        let noInbox = RunNotificationService(run: ModuleRun(moduleID: a), inbox: nil, workspaceID: "w", system: NoSystemNotifications(), onPosted: {})
        await #expect(throws: ShellServiceError.notAvailableYet) { try await noInbox.post(.init(title: "t", body: "b")) }
        let noSystem = RunPermissionService(run: ModuleRun(moduleID: a), system: NoSystemNotifications())
        await #expect(throws: ShellServiceError.notAvailableYet) { try await noSystem.request(.notifications) }
        #expect(await noSystem.status(of: .notifications) == .notDetermined)
    }
}
