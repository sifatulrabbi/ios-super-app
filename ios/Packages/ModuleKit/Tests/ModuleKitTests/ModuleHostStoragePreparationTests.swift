import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// How the host runs storage preparation (where a data migration happens) inside a module's lane.
@MainActor struct ModuleHostStoragePreparationTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    final class PreparingWorkspace: ModuleWorkspace {
        let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        let gate: Gate?
        private let state = Mutex<(migrations: [ModuleStorageMigration?], started: Int, cancelled: Int)>(([], 0, 0))

        init(gate: Gate? = nil) { self.gate = gate }

        var startedCount: Int { state.withLock { $0.started } }
        var cancelledCount: Int { state.withLock { $0.cancelled } }
        var receivedMigration: Bool { state.withLock { $0.migrations.first.map { $0 != nil } ?? false } }

        func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { Set(descriptors.map(\.id)) }
        func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { FileManager.default.temporaryDirectory }
        func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { MemorySettingsStorage() }

        func prepareStorage(for descriptor: ModuleDescriptor, migration: ModuleStorageMigration?) async throws -> URL {
            state.withLock { $0.migrations.append(migration) }
            if let gate {
                do { try await gate.wait() } catch {
                    state.withLock { $0.cancelled += 1 }
                    throw error
                }
            }
            return FileManager.default.temporaryDirectory
        }

        func storageStarted(for descriptor: ModuleDescriptor) async { state.withLock { $0.started += 1 } }
    }

    private static let migration = ModuleStorageMigration(oldestSupportedVersion: 1, migrate: { _, _ in }, validate: { _ in })

    private static func entry(_ id: String, log: ModuleLog, migration: ModuleStorageMigration? = nil, script: @escaping @Sendable () -> StartScript = { .succeed }) -> ModuleEntry {
        let scripted = ModuleEntry.scripted(id: id, name: id, log: log, script: script)
        return ModuleEntry(descriptor: scripted.descriptor, storageMigration: migration, make: scripted.make)
    }

    @Test func theModulesMigrationReachesStoragePreparation() async throws {
        let workspace = PreparingWorkspace()
        let host = ModuleHost(registry: try ModuleRegistry([Self.entry("dev.one", log: log, migration: Self.migration)]), sleep: timer.sleep)

        await host.start(in: workspace)

        await eventually { host.health(ModuleID("dev.one")) == .ready }
        #expect(workspace.receivedMigration)
    }

    /// The old copy of migrated data may only go once the module has really started on the new copy.
    @Test func storageStartedIsReportedOnlyAfterASuccessfulStart() async throws {
        let workspace = PreparingWorkspace()
        let host = ModuleHost(registry: try ModuleRegistry([
            Self.entry("dev.good", log: log),
            Self.entry("dev.bad", log: log) { .fail },
        ]), sleep: timer.sleep)

        await host.start(in: workspace)

        await eventually { host.health(ModuleID("dev.good")) == .ready }
        await eventually { if case .failed = host.health(ModuleID("dev.bad")) { true } else { false } }
        #expect(workspace.startedCount == 1)
    }

    @Test func aStopRequestCancelsStoragePreparationAndNothingIsBuilt() async throws {
        let gate = Gate()
        let workspace = PreparingWorkspace(gate: gate)
        let host = ModuleHost(registry: try ModuleRegistry([Self.entry("dev.one", log: log)]), sleep: timer.sleep)
        await host.start(in: workspace)
        try await Task.sleep(for: .milliseconds(20))

        let stopping = Task { await host.stopAll() }
        await eventually { workspace.cancelledCount == 1 }
        timer.fire()
        await stopping.value

        #expect(log.made("dev.one") == 0)
        gate.open()
    }
}
