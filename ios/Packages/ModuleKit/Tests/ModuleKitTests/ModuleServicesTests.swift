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
}

enum StepSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable { var step: Int }
    static let defaultValue = Value(step: 1)
    static let schemaVersion = 1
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
