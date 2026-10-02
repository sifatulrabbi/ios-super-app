import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import TemplateModule

/// What every module should prove before it is registered. Rename these along with the module when you copy it.
@MainActor struct TemplateModuleTests {
    /// The same entry the app would add to `AppModules.entries`.
    private let entry = ModuleEntry(descriptor: TemplateModule.descriptor, storageMigration: TemplateModule.storageMigration) { TemplateModule(context: $0) }

    @Test func descriptorPassesRegistryChecks() throws {
        let registry = try ModuleRegistry([entry])
        #expect(registry.descriptors == [TemplateModule.descriptor])
        #expect(TemplateModule.descriptor.id.isValid)
    }

    @Test(.timeLimit(.minutes(1))) func aRealHostStartsItToReady() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: TemporaryWorkspace())

        #expect(await eventually { host.health(TemplateModule.descriptor.id) == .ready })
        await host.stopAll()
    }

    @Test(.timeLimit(.minutes(1))) func startsOnAnEmptyStorageRootWithoutPromptingOrPosting() async throws {
        let services = try TestServices()
        try await TemplateModule(context: services.context(id: TemplateModule.descriptor.id)).start()

        #expect(services.permissions.promptCount == 0)
        #expect(services.notifications.posted.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func unreadableDataFailsTheStartWithoutRewritingIt() async throws {
        let services = try TestServices()
        let file = services.root.appendingPathComponent(TemplateStore.fileName)
        try Data("not json".utf8).write(to: file)

        await #expect(throws: TemplateError.unreadableData) {
            try await TemplateModule(context: services.context(id: TemplateModule.descriptor.id)).start()
        }
        #expect(try Data(contentsOf: file) == Data("not json".utf8))
    }

    @Test(.timeLimit(.minutes(1))) func settingsSavedByANewerBuildFailTheStartAndStayUntouched() async throws {
        let newer = StoredModuleSettings(schemaVersion: TemplateSettings.schemaVersion + 1, payload: Data("{}".utf8))
        let services = try TestServices(settings: MemorySettingsStorage(newer))

        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: newer.schemaVersion, expected: TemplateSettings.schemaVersion)) {
            try await TemplateModule(context: services.context(id: TemplateModule.descriptor.id)).start()
        }
        #expect(services.settings.current == newer)
    }

    /// The host calls `stop()` after a start that threw, timed out, or was cancelled, so it must cope with any half-done start.
    @Test(.timeLimit(.minutes(1))) func stopIsSafeWithoutAStartAndWhenRepeated() async throws {
        let module = TemplateModule(context: try TestServices().context(id: TemplateModule.descriptor.id))
        await module.stop()
        await module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func stopIsSafeAfterAFailedStart() async throws {
        let services = try TestServices()
        try Data("not json".utf8).write(to: services.root.appendingPathComponent(TemplateStore.fileName))
        let module = TemplateModule(context: services.context(id: TemplateModule.descriptor.id))

        await #expect(throws: TemplateError.unreadableData) { try await module.start() }
        await module.stop()
    }

    /// Lifecycle hooks may come in any order, back to back, before or after a start: none may throw, trap, or touch data.
    @Test(.timeLimit(.minutes(1))) func lifecycleHooksAreSafeInAnyOrderAndWhenRepeated() async throws {
        let services = try TestServices()
        let module = TemplateModule(context: services.context(id: TemplateModule.descriptor.id))
        await module.didReceiveMemoryWarning()
        try await module.start()
        await module.appDidEnterBackground()
        await module.appDidEnterBackground()
        await module.appWillEnterForeground()
        await module.didReceiveMemoryWarning()
        await module.stop()

        #expect(try TemplateStore(directory: services.root).load() == TemplateData(visits: 0))
    }

    /// The host delivers events to the running template and it stays ready.
    @Test(.timeLimit(.minutes(1))) func aRealHostDeliversLifecycleEventsAndTheModuleStaysReady() async throws {
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: TemporaryWorkspace())
        #expect(await eventually { host.health(TemplateModule.descriptor.id) == .ready })

        await host.deliver(.didEnterBackground)
        await host.deliver(.willEnterForeground)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(host.health(TemplateModule.descriptor.id) == .ready)
        await host.stopAll()
    }

    @Test(.timeLimit(.minutes(1))) func settingsReadTheDefaultUntilSavedThenTheSavedValue() async throws {
        let settings = ModuleSettings(storage: MemorySettingsStorage())
        #expect(try await settings.value(TemplateSettings.self) == TemplateSettings.defaultValue)

        try await settings.set(TemplateSettings.Value(greeting: "Hi"), for: TemplateSettings.self)
        #expect(try await settings.value(TemplateSettings.self).greeting == "Hi")
    }

    @Test(.timeLimit(.minutes(1))) func theScreenShowsTheSettingAndCountsVisitsInPrivateStorage() async throws {
        let services = try TestServices()
        let context = services.context(id: TemplateModule.descriptor.id)
        try await context.settings.set(TemplateSettings.Value(greeting: "Hi"), for: TemplateSettings.self)

        let first = TemplateViewModel(context: context)
        await first.load()
        let second = TemplateViewModel(context: context)
        await second.load()

        #expect(second.greeting == "Hi")
        #expect(second.visits == 2)
        #expect(second.problem == nil)
    }

    /// The screen's file work goes through this `@concurrent` helper, so it stays off the main actor.
    @Test(.timeLimit(.minutes(1))) func recordVisitSavesEachVisitAndLeavesUnreadableDataAlone() async throws {
        let services = try TestServices()
        let store = TemplateStore(directory: services.root)

        #expect(try await store.recordVisit() == TemplateData(visits: 1))
        #expect(try await store.recordVisit() == TemplateData(visits: 2))
        #expect(try store.load() == TemplateData(visits: 2))

        let file = services.root.appendingPathComponent(TemplateStore.fileName)
        try Data("not json".utf8).write(to: file)
        await #expect(throws: TemplateError.unreadableData) { try await store.recordVisit() }
        #expect(try Data(contentsOf: file) == Data("not json".utf8))
    }

    // MARK: Storage migration placeholder

    @Test(.timeLimit(.minutes(1))) func validationAcceptsAnEmptyFolderAndSavedDataButRejectsUnreadableData() async throws {
        let services = try TestServices()
        try await TemplateModule.storageMigration.validate(services.root)

        try TemplateStore(directory: services.root).save(TemplateData(visits: 3))
        try await TemplateModule.storageMigration.validate(services.root)

        try Data("not json".utf8).write(to: services.root.appendingPathComponent(TemplateStore.fileName))
        await #expect(throws: TemplateError.unreadableData) { try await TemplateModule.storageMigration.validate(services.root) }
    }

    /// Bumping `storageSchemaVersion` without writing the step must fail the migration, never pass the data through unchanged.
    @Test(.timeLimit(.minutes(1))) func thePlaceholderHasNoStepsYet() async throws {
        let services = try TestServices()
        await #expect(throws: TemplateError.noMigrationStep(from: 1)) { try await TemplateModule.storageMigration.migrate(1, services.root) }
    }
}
