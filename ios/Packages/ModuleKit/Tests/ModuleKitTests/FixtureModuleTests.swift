import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import FixtureModule

struct FixtureModuleTests {
    private func context() throws -> ModuleContext {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return ModuleContext(
            moduleID: FixtureModule.descriptor.id,
            account: AccountContext(workosUserID: "user_01", workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV"),
            storage: ModuleStorage(rootURL: root),
            logger: ModuleLogger(subsystem: "tests", moduleID: FixtureModule.descriptor.id)
        )
    }

    @Test func descriptorPassesRegistryChecks() throws {
        let registry = try ModuleRegistry([ModuleEntry(descriptor: FixtureModule.descriptor) { FixtureModule(context: $0) }])
        #expect(registry.descriptors == [FixtureModule.descriptor])
    }

    @Test func failOnceThrowsOnTheFirstStartOnly() async throws {
        let script = FixtureModule.StartScript(.failOnce)
        let context = try context()
        await #expect(throws: (any Error).self) { try await FixtureModule(context: context, script: script).start() }
        try await FixtureModule(context: context, script: script).start()
    }

    @Test func hangEndsWhenCancelled() async throws {
        let module = FixtureModule(context: try context(), script: .init(.hang))
        let task = Task { try await module.start() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func counterSurvivesANewInstance() throws {
        let file = try context().storage.rootURL.appendingPathComponent("counter.json")
        #expect(try FixtureCounter(file: file).load() == 0)
        try FixtureCounter(file: file).save(3)
        #expect(try FixtureCounter(file: file).load() == 3)
    }

    @Test func anUnreadableCounterFailsTheStartWithoutRewritingIt() async throws {
        let context = try context()
        let file = context.storage.rootURL.appendingPathComponent("counter.json")
        try Data("not json".utf8).write(to: file)

        await #expect(throws: (any Error).self) { try await FixtureModule(context: context).start() }
        #expect(try Data(contentsOf: file) == Data("not json".utf8))
    }
}
