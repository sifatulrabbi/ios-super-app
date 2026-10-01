import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// A normal trip to the background confirms only the modules that are running.
@MainActor struct ModuleHostConfirmationTests {
    let log = ModuleLog()
    let timer = ManualTimer()

    final class ConfirmingWorkspace: ModuleWorkspace {
        let account = AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        private let confirmed = Mutex<[String]>([])
        var confirmedIDs: [String] { confirmed.withLock { $0 } }
        func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> { Set(descriptors.map(\.id)) }
        func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL { FileManager.default.temporaryDirectory }
        func settingsStorage(for descriptor: ModuleDescriptor) -> any ModuleSettingsStorage { MemorySettingsStorage() }
        func storageConfirmed(for descriptor: ModuleDescriptor) async { confirmed.withLock { $0.append(descriptor.id.rawValue) } }
    }

    @Test func onlyReadyModulesAreConfirmed() async throws {
        let gate = Gate()
        let workspace = ConfirmingWorkspace()
        let host = ModuleHost(registry: try ModuleRegistry([
            .scripted(id: "dev.ready", name: "Ready", log: log),
            .scripted(id: "dev.broken", name: "Broken", log: log) { .fail },
            .scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(gate) },
        ]), sleep: timer.sleep)
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.ready")) == .ready }
        await eventually { if case .failed = host.health(ModuleID("dev.broken")) { true } else { false } }

        await host.confirmRunningModules()

        #expect(workspace.confirmedIDs == ["dev.ready"])
        gate.open()
    }

    @Test func nothingIsConfirmedAfterTheWorkspaceStopped() async throws {
        let workspace = ConfirmingWorkspace()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.one", name: "One", log: log)]), sleep: timer.sleep)
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        let stopping = Task { await host.stopAll() }
        timer.fire()
        await stopping.value

        await host.confirmRunningModules()

        #expect(workspace.confirmedIDs.isEmpty)
    }
}
