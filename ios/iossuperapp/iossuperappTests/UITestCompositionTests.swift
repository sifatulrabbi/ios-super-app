#if DEBUG
import Foundation
import Testing
import ModuleKit
@testable import iossuperapp

/// The UI-test seams that write to disk, checked without launching the app.
@MainActor struct UITestCompositionTests {
    static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private func fixtureFolder(_ root: URL) -> URL {
        root.appendingPathComponent("Accounts/\(Self.workspaceID)/modules/dev.fixture", isDirectory: true)
    }

    /// `-ui-test-fixture-old-data` leaves exactly what a storage-version-1 fixture saved, and no other version folder.
    @Test func oldFixtureDataIsAV1CounterInDataV1() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-seam-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        UITestComposition.seedOldFixtureData(rootURL: root, workspaceID: Self.workspaceID)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fixtureFolder(root).path) == ["data-v1"])
        #expect(try Data(contentsOf: fixtureFolder(root).appendingPathComponent("data-v1/counter.json")) == Data(#"{"count":7}"#.utf8))
    }

    /// Once the fixture has data (here, migrated data-v2), the seam leaves it alone, so a relaunch keeps the migrated count.
    @Test func oldFixtureDataNeverOverwritesExistingFixtureData() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-seam-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = fixtureFolder(root).appendingPathComponent("data-v2", isDirectory: true)
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)

        UITestComposition.seedOldFixtureData(rootURL: root, workspaceID: Self.workspaceID)

        #expect(try FileManager.default.contentsOfDirectory(atPath: fixtureFolder(root).path) == ["data-v2"])
    }

    /// `-ui-test-fixture-cleanup failOnce`: the first run throws, every later one succeeds.
    @Test(.timeLimit(.minutes(1))) func theFailOnceCleanupThrowsOnlyTheFirstTime() async throws {
        let cleanup = UITestComposition.failOnceCleanup()
        let account = AccountContext(workosUserID: "ui-test-user", workspaceID: Self.workspaceID)

        await #expect(throws: FixtureCleanupFailed.self) { try await cleanup(account) }
        try await cleanup(account)
        try await cleanup(account)
    }
}
#endif
