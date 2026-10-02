import Foundation
import Testing
import ModuleKit
@testable import FixtureModule

/// ISA-46: the fixture's real v1 to v2 data migration, from bytes a v1 build saved through `migrate` and `validate`.
@MainActor struct FixtureStorageMigrationTests {
    /// Exactly what a v1 build wrote to `counter.json` after counting to 7. Kept as raw bytes, not encoded from a type, so
    /// a later change to any Swift type can't quietly change what "v1 data" means here.
    static let savedV1 = Data(#"{"count":7}"#.utf8)
    /// The v1 file's last change, which the step carries over as `updatedAt`.
    static let savedAt = Date(timeIntervalSince1970: 1_790_000_000)

    /// A new empty folder. Each test removes it with `defer { remove(folder) }`.
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func remove(_ folder: URL) { try? FileManager.default.removeItem(at: folder) }

    private func counterFile(_ folder: URL) -> URL { folder.appendingPathComponent(FixtureStorage.fileName) }

    /// A `data-v1` folder as a v1 build left it.
    private func savedV1Folder() throws -> URL {
        let folder = try folder()
        try Self.savedV1.write(to: counterFile(folder))
        try FileManager.default.setAttributes([.modificationDate: Self.savedAt], ofItemAtPath: counterFile(folder).path)
        return folder
    }

    private func json(_ file: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    @Test func theDescriptorIsAtVersionTwoAndMigratesFromVersionOne() {
        #expect(FixtureModule.descriptor.storageSchemaVersion == 2)
        #expect(FixtureModule.storageMigration.oldestSupportedVersion == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aSavedV1CounterBecomesTheV2RecordAndValidates() async throws {
        let folder = try savedV1Folder()
        defer { remove(folder) }

        try await FixtureModule.storageMigration.migrate(1, folder)
        try await FixtureModule.storageMigration.validate(folder)

        let record = try json(counterFile(folder))
        #expect(Set(record.keys) == ["count", "updatedAt"])
        #expect(record["count"] as? Int == 7)
        #expect(record["updatedAt"] as? Int64 == 1_790_000_000_000, "updatedAt is the v1 file's last change, in milliseconds")
        #expect(try await FixtureCounter(file: counterFile(folder)).load() == 7)
    }

    /// A v1 build writes nothing until the first Add, so an empty v1 folder is valid and stays empty.
    @Test(.timeLimit(.minutes(1))) func anEmptyV1FolderStaysEmptyAndValidates() async throws {
        let folder = try folder()
        defer { remove(folder) }

        try await FixtureModule.storageMigration.migrate(1, folder)
        try await FixtureModule.storageMigration.validate(folder)

        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aCorruptV1CounterFailsTheStepAndIsLeftAsItWas() async throws {
        let folder = try folder()
        defer { remove(folder) }
        let corrupt = Data(#"{"count":"seven"}"#.utf8)
        try corrupt.write(to: counterFile(folder))

        await #expect(throws: FixtureModule.FixtureError.unreadableCounter) { try await FixtureModule.storageMigration.migrate(1, folder) }
        await #expect(throws: FixtureModule.FixtureError.unreadableCounter) { try await FixtureModule.storageMigration.validate(folder) }
        #expect(try Data(contentsOf: counterFile(folder)) == corrupt)
    }

    /// Validation must catch a step that wrote nothing usable, including one that left the v1 shape in place.
    @Test(.timeLimit(.minutes(1))) func validationRejectsABrokenFileAndAnUnmigratedV1File() async throws {
        let folder = try folder()
        defer { remove(folder) }
        try Data("not json".utf8).write(to: counterFile(folder))
        await #expect(throws: FixtureModule.FixtureError.unreadableCounter) { try await FixtureModule.storageMigration.validate(folder) }

        try Self.savedV1.write(to: counterFile(folder))
        await #expect(throws: FixtureModule.FixtureError.unreadableCounter) { try await FixtureModule.storageMigration.validate(folder) }
    }

    /// The known gap: a missing file means "never saved" (count 0), so validation can't catch a step that dropped it.
    @Test(.timeLimit(.minutes(1))) func validationCannotTellAMissingFileFromNeverSaved() async throws {
        let folder = try folder()
        defer { remove(folder) }
        try await FixtureModule.storageMigration.validate(folder)
    }

    /// A future version bump without its step must fail the migration, never pass the data through unchanged.
    @Test(.timeLimit(.minutes(1))) func thereIsNoStepFromVersionTwoYet() async throws {
        let folder = try folder()
        defer { remove(folder) }
        await #expect(throws: FixtureModule.FixtureError.noMigrationStep(from: 2)) { try await FixtureModule.storageMigration.migrate(2, folder) }
    }

    @Test(.timeLimit(.minutes(1))) func theModuleStartsOnMigratedDataShowsTheCountAndSavesTheV2Record() async throws {
        let folder = try savedV1Folder()
        defer { remove(folder) }
        try await FixtureModule.storageMigration.migrate(1, folder)
        try await FixtureModule.storageMigration.validate(folder)
        let context = ModuleContext.forTests(id: FixtureModule.descriptor.id, root: folder)

        try await FixtureModule(context: context).start()
        let model = FixtureViewModel(counter: FixtureCounter(file: counterFile(folder)), context: context)
        await model.load()
        #expect(model.count == 7)

        let before = Int64(Date().timeIntervalSince1970 * 1_000)
        await model.increment()
        let record = try json(counterFile(folder))
        #expect(model.count == 8)
        #expect(record["count"] as? Int == 8)
        #expect(try #require(record["updatedAt"] as? Int64) >= before, "Saving stamps the change time")
    }

    // MARK: The screen's file work, on the counter actor

    /// Building the screen's model reads nothing: the count arrives with `load()`, which reads on the counter actor.
    @Test(.timeLimit(.minutes(1))) func theScreenModelReadsTheCountOnlyInLoad() async throws {
        let folder = try savedV1Folder()
        defer { remove(folder) }
        try await FixtureModule.storageMigration.migrate(1, folder)
        let model = FixtureViewModel(counter: FixtureCounter(file: counterFile(folder)), context: ModuleContext.forTests(id: FixtureModule.descriptor.id, root: folder))

        #expect(model.count == nil)
        await model.load()
        #expect(model.count == 7)
        #expect(model.problem == nil)
    }

    /// A load that finishes after an Add must not put back the older count it read.
    @Test(.timeLimit(.minutes(1))) func aLoadNeverReplacesACountAnAddAlreadySet() async throws {
        let folder = try folder()
        defer { remove(folder) }
        let counter = FixtureCounter(file: counterFile(folder))
        let model = FixtureViewModel(counter: counter, context: ModuleContext.forTests(id: FixtureModule.descriptor.id, root: folder))

        await model.increment()
        try Data(#"{"count":5,"updatedAt":1790000000000}"#.utf8).write(to: counterFile(folder))
        await model.load()

        #expect(model.count == 1)
    }

    /// Once a count is showing, a later failed read doesn't claim the count is unreadable.
    @Test(.timeLimit(.minutes(1))) func aFailedReadAfterAnAddShowsNoReadProblem() async throws {
        let folder = try folder()
        defer { remove(folder) }
        let model = FixtureViewModel(counter: FixtureCounter(file: counterFile(folder)), context: ModuleContext.forTests(id: FixtureModule.descriptor.id, root: folder))

        await model.increment()
        try Data("not json".utf8).write(to: counterFile(folder))
        await model.load()

        #expect(model.count == 1)
        #expect(model.problem == nil)
    }

    /// An unreadable counter shows a problem and is never overwritten by Add.
    @Test(.timeLimit(.minutes(1))) func anUnreadableCounterShowsAProblemAndAddLeavesItAlone() async throws {
        let folder = try folder()
        defer { remove(folder) }
        let broken = Data("not json".utf8)
        try broken.write(to: counterFile(folder))
        let model = FixtureViewModel(counter: FixtureCounter(file: counterFile(folder)), context: ModuleContext.forTests(id: FixtureModule.descriptor.id, root: folder))

        await model.load()
        #expect(model.count == nil)
        #expect(model.problem == "Could not read the count.")

        await model.increment()
        #expect(model.count == nil)
        #expect(model.problem == "Could not save the count.")
        #expect(try Data(contentsOf: counterFile(folder)) == broken)
    }
}
