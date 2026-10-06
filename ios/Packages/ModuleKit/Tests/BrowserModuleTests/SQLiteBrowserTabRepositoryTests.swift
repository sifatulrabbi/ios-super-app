import Foundation
import GRDB
import Synchronization
import Testing
import ModuleKit
@testable import BrowserModule

/// The tabs file on real SQLite in a temporary folder (ISA-75).
struct SQLiteBrowserTabRepositoryTests {
    private let a = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
    private let b = "01J9ZQ3M6V8X0B2C4D5E6F7G8B"
    private let c = "01J9ZQ3M6V8X0B2C4D5E6F7G8C"

    /// The SQL a v1 build runs on a new file, copied here as text, so a change to `BrowserSchema.V1` shows up as a
    /// difference from what shipped.
    private static let shippedV1SQL = """
        CREATE TABLE tabs (
            id TEXT PRIMARY KEY NOT NULL,
            position INTEGER NOT NULL UNIQUE,
            url TEXT,
            title TEXT NOT NULL,
            selected INTEGER NOT NULL
        );
        CREATE UNIQUE INDEX tabs_one_selected ON tabs(selected) WHERE selected = 1;
        PRAGMA user_version = 1;
        """

    private func repository(_ folder: TemporaryFolder) -> SQLiteBrowserTabRepository {
        SQLiteBrowserTabRepository(directory: folder.url)
    }

    private func userVersion(_ file: URL) throws -> Int {
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? -1 }
    }

    /// The schema objects' SQL, sorted, for comparing two files' shapes.
    private func schema(_ file: URL) throws -> [String] {
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try queue.read { try String.fetchAll($0, sql: "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY name") }
    }

    private func write(_ file: URL, _ sql: String) throws {
        let queue = try DatabaseQueue(path: file.path)
        try queue.write { try $0.execute(sql: sql) }
        try queue.close()
    }

    private func tab(_ id: String, _ address: String?, _ title: String) -> SavedTab {
        SavedTab(id: id, url: address.flatMap(URL.init(string:)), title: title)
    }

    @Test func theFileVersionIsTheDescriptorsStorageVersion() {
        #expect(BrowserSchema.version == BrowserModule.descriptor.storageSchemaVersion)
    }

    // MARK: Open and close

    @Test(.timeLimit(.minutes(1))) func openCreatesTheFileWithExactlyTheShippedV1Schema() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        #expect(!FileManager.default.fileExists(atPath: folder.tabsFile.path), "init touches no files")

        try await repository.open()
        await repository.close()

        let shipped = try TemporaryFolder()
        try write(shipped.tabsFile, Self.shippedV1SQL)
        #expect(try schema(folder.tabsFile) == schema(shipped.tabsFile))
        #expect(try userVersion(folder.tabsFile) == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == [BrowserSchema.fileName], "Only the database file: no journal or WAL file beside it")
    }

    @Test(.timeLimit(.minutes(1))) func callsBeforeOpenThrowNotOpenAndAfterCloseThrowClosed() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        await #expect(throws: BrowserTabRepositoryError.notOpen) { try await repository.load() }
        await #expect(throws: BrowserTabRepositoryError.notOpen) { try await repository.save(.empty) }

        try await repository.open()
        try await repository.open() // repeat while open is fine
        await repository.close()
        await repository.close()

        await #expect(throws: BrowserTabRepositoryError.closed) { try await repository.load() }
        await #expect(throws: BrowserTabRepositoryError.closed) { try await repository.save(.empty) }
        await #expect(throws: BrowserTabRepositoryError.closed) { try await repository.open() }
    }

    /// `stop()` can't throw, so a close that fails is reported, by the error's type only, and later calls still throw.
    @Test(.timeLimit(.minutes(1))) func aCloseThatFailsIsReportedByTypeOnlyAndLaterCallsStillThrowClosed() async throws {
        struct CloseFailed: Error { let detail = "https://private.example.com" }
        let folder = try TemporaryFolder()
        let reported = Mutex<[String]>([])
        let repository = SQLiteBrowserTabRepository(
            directory: folder.url,
            closeDatabase: { _ in throw CloseFailed() },
            reportCloseFailure: { error in reported.withLock { $0.append(SQLiteBrowserTabRepository.closeFailureMessage(error)) } }
        )
        try await repository.open()

        await repository.close()
        await repository.close()

        #expect(reported.withLock { $0 } == ["Browser could not close its tabs file: CloseFailed"])
        await #expect(throws: BrowserTabRepositoryError.closed) { try await repository.load() }
    }

    /// The actor runs one call at a time: a close asked for while a save is in its transaction waits for the save, so the
    /// save lands whole and the file closes after it.
    @Test(.timeLimit(.minutes(1))) func aCloseInTheMiddleOfASaveWaitsForTheSave() async throws {
        let folder = try TemporaryFolder()
        let order = Mutex<[String]>([])
        let saving = DispatchSemaphore(value: 0)
        let repository = SQLiteBrowserTabRepository(
            directory: folder.url,
            closeDatabase: { queue in
                order.withLock { $0.append("close") }
                try queue.close()
            },
            duringSave: {
                order.withLock { $0.append("save in its transaction") }
                saving.wait()
            }
        )
        try await repository.open()
        let saved = SavedTabs(tabs: [tab(a, "https://example.com/a", "A"), tab(b, nil, "")], selectedID: b)

        let save = Task { try await repository.save(saved) }
        #expect(await eventually { order.withLock { $0 } == ["save in its transaction"] })
        let close = Task { await repository.close() }
        saving.signal()
        try await save.value
        await close.value

        #expect(order.withLock { $0 } == ["save in its transaction", "close"])
        let reopened = self.repository(folder)
        try await reopened.open()
        #expect(try await reopened.load() == saved)
        await reopened.close()
    }

    @Test(.timeLimit(.minutes(1))) func closeWithoutOpenIsSafeAndCreatesNothing() async throws {
        let folder = try TemporaryFolder()
        await repository(folder).close()
        #expect(!FileManager.default.fileExists(atPath: folder.tabsFile.path))
    }

    // MARK: Files it refuses, untouched

    @Test(.timeLimit(.minutes(1))) func aFileWithAnotherUserVersionFailsToOpenAndIsNotRewritten() async throws {
        let folder = try TemporaryFolder()
        try write(folder.tabsFile, Self.shippedV1SQL + "\nPRAGMA user_version = 2;")
        let before = try Data(contentsOf: folder.tabsFile)

        await #expect(throws: BrowserTabRepositoryError.unsupportedSchema(found: 2)) { try await repository(folder).open() }

        #expect(try Data(contentsOf: folder.tabsFile) == before)
    }

    /// Version 0 with tables is someone else's file, not an empty one: refused, not written over.
    @Test(.timeLimit(.minutes(1))) func aVersionZeroFileWithTablesIsRefusedNotInitialized() async throws {
        let folder = try TemporaryFolder()
        try write(folder.tabsFile, "CREATE TABLE something (x INTEGER)")
        let before = try Data(contentsOf: folder.tabsFile)

        await #expect(throws: BrowserTabRepositoryError.unsupportedSchema(found: 0)) { try await repository(folder).open() }

        #expect(try Data(contentsOf: folder.tabsFile) == before)
    }

    @Test(.timeLimit(.minutes(1))) func aCurrentVersionFileWithoutTheTabsTableIsRefusedAndLeftAlone() async throws {
        let folder = try TemporaryFolder()
        try write(folder.tabsFile, "CREATE TABLE something (x INTEGER); PRAGMA user_version = 1;")
        let before = try Data(contentsOf: folder.tabsFile)

        await #expect(throws: BrowserTabRepositoryError.damagedSchema) { try await repository(folder).open() }

        #expect(try Data(contentsOf: folder.tabsFile) == before)
    }

    @Test(.timeLimit(.minutes(1))) func aCurrentVersionFileWithAColumnMissingIsRefused() async throws {
        let folder = try TemporaryFolder()
        try write(folder.tabsFile, "CREATE TABLE tabs (id TEXT PRIMARY KEY NOT NULL, position INTEGER NOT NULL, url TEXT, title TEXT NOT NULL); PRAGMA user_version = 1;")
        let before = try Data(contentsOf: folder.tabsFile)

        await #expect(throws: BrowserTabRepositoryError.damagedSchema) { try await repository(folder).open() }

        #expect(try Data(contentsOf: folder.tabsFile) == before)
    }

    @Test(.timeLimit(.minutes(1))) func bytesThatArentSQLiteFailToOpenAndAreLeftAlone() async throws {
        let folder = try TemporaryFolder()
        let garbage = Data(String(repeating: "not a database ", count: 100).utf8)
        try garbage.write(to: folder.tabsFile)

        await #expect(throws: (any Error).self) { try await repository(folder).open() }

        #expect(try Data(contentsOf: folder.tabsFile) == garbage)
    }

    /// A crash right after SQLite made the file, before the schema went in, leaves an empty file; it is initialized.
    @Test(.timeLimit(.minutes(1))) func anEmptyFileIsInitialized() async throws {
        let folder = try TemporaryFolder()
        try Data().write(to: folder.tabsFile)
        let repository = repository(folder)

        try await repository.open()
        #expect(try await repository.load() == .empty)
        await repository.close()

        #expect(try userVersion(folder.tabsFile) == 1)
    }

    // MARK: Tabs

    @Test(.timeLimit(.minutes(1))) func savedTabsComeBackInOrderWithTheSelectionAfterAReopen() async throws {
        let folder = try TemporaryFolder()
        let saved = SavedTabs(tabs: [tab(b, "https://example.com/b", "B"), tab(a, nil, ""), tab(c, "http://127.0.0.1:8080/one", "Page one")], selectedID: c)
        let first = repository(folder)
        try await first.open()
        try await first.save(saved)
        await first.close()

        let second = repository(folder)
        try await second.open()
        #expect(try await second.load() == saved)
        await second.close()
    }

    @Test(.timeLimit(.minutes(1))) func aSaveReplacesTheWholeList() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        try await repository.open()
        try await repository.save(SavedTabs(tabs: [tab(a, nil, ""), tab(b, nil, "")], selectedID: a))

        let next = SavedTabs(tabs: [tab(c, "https://example.com", "C")], selectedID: c)
        try await repository.save(next)

        #expect(try await repository.load() == next)
        await repository.close()
    }

    /// A save that fails partway (here two tabs with one ID) leaves the last saved list exactly as it was.
    @Test(.timeLimit(.minutes(1))) func aFailedSaveLeavesTheLastListAsItWas() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        try await repository.open()
        let kept = SavedTabs(tabs: [tab(a, "https://example.com", "A")], selectedID: a)
        try await repository.save(kept)

        await #expect(throws: (any Error).self) {
            try await repository.save(SavedTabs(tabs: [tab(b, nil, ""), tab(b, nil, "")], selectedID: b))
        }

        #expect(try await repository.load() == kept)
        await repository.close()
    }

    /// The repo's rule for IDs: normalize case at the input boundary. A file is input, so lowercase tab IDs read back
    /// uppercase, the selection with them.
    @Test(.timeLimit(.minutes(1))) func lowercaseTabIDsInTheFileLoadUppercase() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        try await repository.open()
        await repository.close()
        try write(folder.tabsFile, "INSERT INTO tabs VALUES ('\(a.lowercased())', 0, 'https://example.com/a', 'A', 1); INSERT INTO tabs VALUES ('\(b.lowercased())', 1, NULL, '', 0);")

        let reopened = self.repository(folder)
        try await reopened.open()
        let loaded = try await reopened.load()
        await reopened.close()

        #expect(loaded.tabs.map(\.id) == [a, b])
        #expect(loaded.selectedID == a)
    }

    @Test(.timeLimit(.minutes(1))) func noSelectionLoadsAsNone() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        try await repository.open()
        let saved = SavedTabs(tabs: [tab(a, nil, "")], selectedID: nil)
        try await repository.save(saved)

        #expect(try await repository.load() == saved)
        await repository.close()
    }

    /// The partial unique index: the file itself never holds two selected tabs.
    @Test(.timeLimit(.minutes(1))) func theFileRefusesTwoSelectedTabs() async throws {
        let folder = try TemporaryFolder()
        let repository = repository(folder)
        try await repository.open()
        await repository.close()

        #expect(throws: (any Error).self) {
            try write(folder.tabsFile, "INSERT INTO tabs VALUES ('\(a)', 0, NULL, '', 1); INSERT INTO tabs VALUES ('\(b)', 1, NULL, '', 1);")
        }
    }
}
