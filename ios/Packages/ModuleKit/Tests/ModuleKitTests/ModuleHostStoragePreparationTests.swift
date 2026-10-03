import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// How the host runs storage preparation (where a data migration happens) inside a module's lane.
@MainActor struct ModuleHostStoragePreparationTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    final class PreparingWorkspace: CountsStorageStarted {
        let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        let gate: Gate?
        /// Holds every `storageStarted` report until opened, like a slow removal of a migration's old copy.
        private let startedGate: Gate?
        private let state = Mutex<(migrations: [ModuleStorageMigration?], started: Int, cancelled: Int)>(([], 0, 0))

        init(gate: Gate? = nil, holdingStorageStartedUntil startedGate: Gate? = nil) {
            self.gate = gate
            self.startedGate = startedGate
        }

        /// Storage preparations that have begun.
        var preparedCount: Int { state.withLock { $0.migrations.count } }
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

        func storageStarted(for descriptor: ModuleDescriptor) async {
            await startedGate?.waitIgnoringCancellation()
            state.withLock { $0.started += 1 }
        }
    }

    private static let migration = ModuleStorageMigration(oldestSupportedVersion: 1, migrate: { _, _ in }, validate: { _ in })

    private static func entry(_ id: String, log: ModuleLog, migration: ModuleStorageMigration? = nil, script: @escaping @Sendable () -> StartScript = { .succeed }) -> ModuleEntry {
        let scripted = ModuleEntry.scripted(id: id, name: id, log: log, script: script)
        return ModuleEntry(descriptor: scripted.descriptor, storageMigration: migration, make: scripted.make)
    }

    @Test(.timeLimit(.minutes(1))) func theModulesMigrationReachesStoragePreparation() async throws {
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

        // Ready shows before the report (see the test below), so wait for the report itself. A failed start ends with
        // its failure, so once dev.bad shows it, dev.bad has nothing left to report.
        await settle(host, in: workspace, ModuleID("dev.good"), startedCount: 1)
        await eventually { if case .failed = host.health(ModuleID("dev.bad")) { true } else { false } }
        #expect(workspace.startedCount == 1)
    }

    /// The module counts as ready before `storageStarted` returns, so a slow removal of a migration's old copy never holds
    /// Home back. That order is why a test must wait for the report itself, not for ready (ISA-80: a test read the count
    /// as soon as the module was ready and saw 0 when the report had not run yet).
    @Test(.timeLimit(.minutes(1))) func readyShowsBeforeStorageStartedReturns() async throws {
        let reportHeld = Gate()
        let workspace = PreparingWorkspace(holdingStorageStartedUntil: reportHeld)
        let host = ModuleHost(registry: try ModuleRegistry([Self.entry("dev.one", log: log)]), sleep: timer.sleep)

        await host.start(in: workspace)
        await whenObserved { host.health(ModuleID("dev.one")) == .ready }
        #expect(workspace.startedCount == 0, "The report is still held")

        reportHeld.open()
        await eventually { workspace.startedCount == 1 }
        #expect(host.health(ModuleID("dev.one")) == .ready)
    }

    @Test(.timeLimit(.minutes(1))) func aStopRequestCancelsStoragePreparationAndNothingIsBuilt() async throws {
        let gate = Gate()
        let workspace = PreparingWorkspace(gate: gate)
        let host = ModuleHost(registry: try ModuleRegistry([Self.entry("dev.one", log: log)]), sleep: timer.sleep)
        await host.start(in: workspace)
        // The preparation must have begun: a stop requested before the start runs skips it, so nothing would be cancelled.
        await eventually { workspace.preparedCount == 1 }

        let stopping = Task { await host.stopAll() }
        await eventually { workspace.cancelledCount == 1 }
        timer.fire()
        await stopping.value

        #expect(log.made("dev.one") == 0)
        gate.open()
    }
}
