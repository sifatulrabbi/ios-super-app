import Foundation
import Synchronization
import Testing
import ModuleKit
@testable import iossuperapp

/// The `FileOps` seam and its kill-at-any-step double (ISA-36 slice 4). No production code uses the seam yet.
struct FileOpsTests {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("isa36-fileops-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Every entry under `root`: its relative path, its contents (or "dir"), its file protection, and its POSIX permissions.
    /// The simulator doesn't report protection back, so the permissions are what prove attributes really pass through.
    private func snapshot(_ root: URL) throws -> [String: String] {
        let files = FileManager.default
        var result: [String: String] = [:]
        for path in try files.subpathsOfDirectory(atPath: root.path) {
            let url = root.appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            _ = files.fileExists(atPath: url.path, isDirectory: &isDirectory)
            let contents = isDirectory.boolValue ? "dir" : String(decoding: try Data(contentsOf: url), as: UTF8.self)
            let attributes = try files.attributesOfItem(atPath: url.path)
            let protection = (attributes[.protectionKey] as? FileProtectionType)?.rawValue ?? "none"
            let permissions = (attributes[.posixPermissions] as? NSNumber).map { String($0.intValue, radix: 8) } ?? "none"
            result[path] = "\(contents) [\(protection)] [\(permissions)]"
        }
        return result
    }

    private func write(_ text: String, _ url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    // MARK: .live

    /// The same script run through `.live` and through the direct calls today's code makes leaves the same tree, contents,
    /// and protection, and reads the same.
    @Test func liveDoesExactlyWhatTheDirectCallsDo() throws {
        let viaLive = try root(), direct = try root()
        defer { try? FileManager.default.removeItem(at: viaLive); try? FileManager.default.removeItem(at: direct) }

        let live = FileOps.live
        let a = viaLive.appendingPathComponent("a", isDirectory: true)
        try live.createDirectory(at: a.appendingPathComponent("x/y", isDirectory: true), withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700])
        try live.createDirectory(at: a.appendingPathComponent("b", isDirectory: true), withIntermediateDirectories: false)
        try live.write(Data("{\"stamp\":\"1\"}".utf8), to: a.appendingPathComponent("marker.json"), options: [.atomic, .completeFileProtection])
        try live.write(Data("two".utf8), to: a.appendingPathComponent("b/file.txt"))
        try live.copyItem(at: a.appendingPathComponent("b", isDirectory: true), to: a.appendingPathComponent("c", isDirectory: true))
        try live.moveItem(at: a.appendingPathComponent("c", isDirectory: true), to: a.appendingPathComponent(".clearing-c", isDirectory: true))
        try live.setAttributes([.protectionKey: FileProtectionType.complete, .posixPermissions: 0o600], ofItemAtPath: a.appendingPathComponent("marker.json").path)
        try write("old", a.appendingPathComponent("backup.sqlite"))
        try write("new", a.appendingPathComponent("backup.sqlite.tmp"))
        let liveReplaced = try live.replaceItemAt(a.appendingPathComponent("backup.sqlite"), withItemAt: a.appendingPathComponent("backup.sqlite.tmp"))
        try live.removeItem(at: a.appendingPathComponent("b", isDirectory: true))
        let liveListing = try live.contentsOfDirectory(atPath: a.path).sorted()
        let liveExists = [live.fileExists(atPath: a.appendingPathComponent(".clearing-c").path), live.fileExists(atPath: a.appendingPathComponent("b").path)]

        let files = FileManager.default
        let d = direct.appendingPathComponent("a", isDirectory: true)
        try files.createDirectory(at: d.appendingPathComponent("x/y", isDirectory: true), withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700])
        try files.createDirectory(at: d.appendingPathComponent("b", isDirectory: true), withIntermediateDirectories: false)
        try Data("{\"stamp\":\"1\"}".utf8).write(to: d.appendingPathComponent("marker.json"), options: [.atomic, .completeFileProtection])
        try Data("two".utf8).write(to: d.appendingPathComponent("b/file.txt"))
        try files.copyItem(at: d.appendingPathComponent("b", isDirectory: true), to: d.appendingPathComponent("c", isDirectory: true))
        try files.moveItem(at: d.appendingPathComponent("c", isDirectory: true), to: d.appendingPathComponent(".clearing-c", isDirectory: true))
        try files.setAttributes([.protectionKey: FileProtectionType.complete, .posixPermissions: 0o600], ofItemAtPath: d.appendingPathComponent("marker.json").path)
        try write("old", d.appendingPathComponent("backup.sqlite"))
        try write("new", d.appendingPathComponent("backup.sqlite.tmp"))
        let directReplaced = try files.replaceItemAt(d.appendingPathComponent("backup.sqlite"), withItemAt: d.appendingPathComponent("backup.sqlite.tmp"))
        try files.removeItem(at: d.appendingPathComponent("b", isDirectory: true))
        let directListing = try files.contentsOfDirectory(atPath: d.path).sorted()
        let directExists = [files.fileExists(atPath: d.appendingPathComponent(".clearing-c").path), files.fileExists(atPath: d.appendingPathComponent("b").path)]

        #expect(try snapshot(viaLive) == snapshot(direct))
        #expect(try snapshot(viaLive)["a/backup.sqlite"]?.hasPrefix("new") == true)
        // The attributes really reached the disk, so the equality above is not two empty sides agreeing.
        #expect(try snapshot(viaLive)["a/x/y"]?.hasSuffix("[700]") == true)
        #expect(try snapshot(viaLive)["a/marker.json"]?.hasSuffix("[600]") == true)
        #expect(liveListing == directListing)
        #expect(liveExists == directExists && liveExists == [true, false])
        #expect(liveReplaced?.lastPathComponent == directReplaced?.lastPathComponent)
    }

    /// A failing operation fails the same way through `.live` as directly: same error domain and code, nothing changed.
    @Test func liveFailsExactlyLikeTheDirectCalls() throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let missing = folder.appendingPathComponent("missing")
        let elsewhere = folder.appendingPathComponent("elsewhere")
        try write("kept", folder.appendingPathComponent("taken"))

        func code(_ body: () throws -> Void) -> String {
            do { try body(); return "no error" } catch { return "\((error as NSError).domain) \((error as NSError).code)" }
        }
        let cases: [(String, String)] = [
            (code { try FileOps.live.moveItem(at: missing, to: elsewhere) }, code { try FileManager.default.moveItem(at: missing, to: elsewhere) }),
            (code { try FileOps.live.removeItem(at: missing) }, code { try FileManager.default.removeItem(at: missing) }),
            (code { try FileOps.live.copyItem(at: missing, to: elsewhere) }, code { try FileManager.default.copyItem(at: missing, to: elsewhere) }),
            (code { _ = try FileOps.live.contentsOfDirectory(atPath: missing.path) }, code { _ = try FileManager.default.contentsOfDirectory(atPath: missing.path) }),
            (code { try FileOps.live.createDirectory(at: folder.appendingPathComponent("taken"), withIntermediateDirectories: false) }, code { try FileManager.default.createDirectory(at: folder.appendingPathComponent("taken"), withIntermediateDirectories: false) }),
            (code { try FileOps.live.setAttributes([.posixPermissions: 0o600], ofItemAtPath: missing.path) }, code { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: missing.path) }),
            (code { try FileOps.live.write(Data("marker".utf8), to: missing.appendingPathComponent("marker.json"), options: [.atomic, .completeFileProtection]) }, code { try Data("marker".utf8).write(to: missing.appendingPathComponent("marker.json"), options: [.atomic, .completeFileProtection]) }),
            (code { _ = try FileOps.live.replaceItemAt(folder.appendingPathComponent("taken"), withItemAt: missing) }, code { _ = try FileManager.default.replaceItemAt(folder.appendingPathComponent("taken"), withItemAt: missing) }),
            // The simulator accepts a protection class even on a missing path; whatever it does, `.live` does the same.
            (code { try FileOps.live.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: missing.path) }, code { try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: missing.path) }),
        ]
        for (index, (live, direct)) in cases.enumerated() {
            #expect(live == direct, "case \(index)")
            if index < cases.count - 1 { #expect(live != "no error", "case \(index)") }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["taken"])
    }

    @Test func liveLetsEveryCheckpointThrough() throws {
        try FileOps.live.checkpoint("beforeClearingRows")
        try FileOps().checkpoint("anything")
    }

    // MARK: CrashingFileOps

    /// One counter numbers file operations and checkpoints together, in the order they happen. Reads don't count.
    @Test func oneCounterCoversFileOperationsAndCheckpoints() throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let crash = CrashingFileOps()
        let files = crash.files
        let live = folder.appendingPathComponent("dev.fixture", isDirectory: true)
        let clearing = folder.appendingPathComponent(".clearing-x", isDirectory: true)

        try files.createDirectory(at: live, withIntermediateDirectories: false)
        _ = files.fileExists(atPath: live.path)
        try files.moveItem(at: live, to: clearing)
        try crash.checkpoint("beforeClearingRows")
        _ = try files.contentsOfDirectory(atPath: folder.path)
        try files.checkpoint("afterRows")
        try files.removeItem(at: clearing)

        #expect(crash.steps == [
            .createDirectory(live.path),
            .moveItem(from: live.path, to: clearing.path),
            .checkpoint("beforeClearingRows"),
            .checkpoint("afterRows"),
            .removeItem(clearing.path),
        ])
        #expect(crash.steps.map(\.description) == ["createDirectory dev.fixture", "moveItem dev.fixture -> .clearing-x", "checkpoint beforeClearingRows", "checkpoint afterRows", "removeItem .clearing-x"])
        #expect(!crash.tripped && crash.blocked.isEmpty)
    }

    /// The ISA-23 boundary: a kill that lands on the checkpoint after a successful rename stops the database write, and the
    /// catch block's move back has no effect either, so the marked folder stays, as after a real kill.
    @Test func aKillCanLandBetweenARenameAndTheDatabaseWrite() throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let live = folder.appendingPathComponent("dev.fixture", isDirectory: true)
        let clearing = folder.appendingPathComponent(".clearing-x", isDirectory: true)
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false)
        let crash = CrashingFileOps(killBefore: 1)
        var rowsDeleted = false

        #expect(throws: CrashingFileOps.Killed.self) {
            try crash.files.moveItem(at: live, to: clearing)
            do {
                try crash.checkpoint("beforeClearingRows")
                rowsDeleted = true
            } catch {
                try? crash.files.moveItem(at: clearing, to: live)
                throw error
            }
        }

        #expect(!rowsDeleted)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [".clearing-x"])
        #expect(crash.steps == [.moveItem(from: live.path, to: clearing.path)])
        #expect(crash.blocked == [.checkpoint("beforeClearingRows"), .moveItem(from: clearing.path, to: live.path)])
    }

    /// Once tripped, no kind of step has any effect, and the double stays tripped.
    @Test func afterTheKillNoStepHasAnyEffect() throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("dir", isDirectory: true), withIntermediateDirectories: false)
        try write("source", folder.appendingPathComponent("source.txt"))
        try write("old", folder.appendingPathComponent("old.txt"))
        try write("new", folder.appendingPathComponent("new.txt"))
        let before = try snapshot(folder)
        let crash = CrashingFileOps(killBefore: 0)
        let files = crash.files

        let attempts: [() throws -> Void] = [
            { try files.createDirectory(at: folder.appendingPathComponent("made", isDirectory: true), withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete]) },
            { try files.write(Data("marker".utf8), to: folder.appendingPathComponent("marker.json"), options: [.atomic, .completeFileProtection]) },
            { try files.copyItem(at: folder.appendingPathComponent("source.txt"), to: folder.appendingPathComponent("copy.txt")) },
            { try files.moveItem(at: folder.appendingPathComponent("source.txt"), to: folder.appendingPathComponent("moved.txt")) },
            { try files.removeItem(at: folder.appendingPathComponent("dir", isDirectory: true)) },
            { try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: folder.appendingPathComponent("old.txt").path) },
            { _ = try files.replaceItemAt(folder.appendingPathComponent("old.txt"), withItemAt: folder.appendingPathComponent("new.txt")) },
            { try files.checkpoint("afterRename") },
            { try crash.checkpoint("journal.update.failed") },
        ]
        for attempt in attempts {
            #expect(throws: CrashingFileOps.Killed.self) { try attempt() }
        }

        #expect(try snapshot(folder) == before)
        #expect(crash.steps.isEmpty)
        #expect(crash.blocked.count == attempts.count)
        #expect(crash.tripped)
    }

    /// `killBefore: n` lets exactly the first `n` steps happen, for every `n` a clean run allows; `n` equal to the clean
    /// run's count stops nothing. This is the shape of every exhaustive kill sweep.
    @Test(arguments: 0...4) func aKillBeforeStepNLetsExactlyNStepsHappen(n: Int) throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let crash = CrashingFileOps(killBefore: n)
        let files = crash.files
        let live = folder.appendingPathComponent("data", isDirectory: true)
        let marked = folder.appendingPathComponent(".erasing-x", isDirectory: true)

        let script: [() throws -> Void] = [
            { try files.createDirectory(at: live, withIntermediateDirectories: false) },
            { try files.moveItem(at: live, to: marked) },
            { try files.checkpoint("beforeRows") },
            { try files.removeItem(at: marked) },
        ]
        for step in script { try? step() }

        let expected: [[String]] = [[], ["data"], [".erasing-x"], [".erasing-x"], []]
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == expected[n])
        #expect(crash.steps.count == min(n, script.count))
        #expect(crash.blocked.count == script.count - min(n, script.count))
        #expect(crash.tripped == (n < script.count))
    }

    /// The documented limit: reads still see the real disk after the kill, are never blocked, and never count. That is why
    /// tests relaunch with fresh objects and assert only on disk and database state.
    @Test func readsStillTellTheTruthAfterTheKill() throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        try write("kept", folder.appendingPathComponent("kept.txt"))
        let crash = CrashingFileOps(killBefore: 0)
        let files = crash.files
        #expect(throws: CrashingFileOps.Killed.self) { try files.removeItem(at: folder.appendingPathComponent("kept.txt")) }

        #expect(files.fileExists(atPath: folder.appendingPathComponent("kept.txt").path))
        #expect(try files.contentsOfDirectory(atPath: folder.path) == ["kept.txt"])
        #expect(crash.blocked == [.removeItem(folder.appendingPathComponent("kept.txt").path)])
        #expect(crash.steps.isEmpty)
    }

    /// A step the double lets through can still fail on its own; it counts all the same, so the step numbers of a clean run
    /// and a kill run line up.
    @Test func aStepThatFailsOnItsOwnStillCounts() throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let crash = CrashingFileOps()
        let missing = folder.appendingPathComponent("missing")

        #expect(throws: CocoaError.self) { try crash.files.removeItem(at: missing) }
        #expect(crash.steps == [.removeItem(missing.path)])
        #expect(!crash.tripped)
    }

    /// A negative kill point acts like 0: nothing happens at all.
    @Test func aNegativeKillPointStopsTheFirstStep() throws {
        let crash = CrashingFileOps(killBefore: -3)
        #expect(throws: CrashingFileOps.Killed.self) { try crash.checkpoint("first") }
        #expect(crash.steps.isEmpty)
        #expect(crash.blocked == [.checkpoint("first")])
    }

    /// Callers on several threads at once: exactly `killBefore` steps happen and nothing slips through after the trip.
    /// Which caller's steps land first is not repeatable, which is why one sweep drives one call path at a time.
    @Test(.timeLimit(.minutes(1))) func concurrentCallersLetNothingThroughAfterTheKill() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let crash = CrashingFileOps(killBefore: 50)
        let files = crash.files

        await withTaskGroup(of: Void.self) { group in
            for caller in 0..<8 {
                group.addTask {
                    for step in 0..<20 {
                        if step.isMultiple(of: 2) {
                            try? files.write(Data("x".utf8), to: folder.appendingPathComponent("\(caller)-\(step)"))
                        } else {
                            try? crash.checkpoint("\(caller)-\(step)")
                        }
                    }
                }
            }
        }

        let writes = crash.steps.filter { if case .write = $0 { true } else { false } }.count
        #expect(crash.steps.count == 50)
        #expect(crash.blocked.count == 160 - 50)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == writes)
    }

    // MARK: KillAwareMigrationJournal

    private let fixture = ModuleID("dev.fixture")

    /// Journal writes are steps on the same counter as file operations and checkpoints; reads are not.
    @Test func journalWritesCountOnTheSharedCounter() throws {
        let crash = CrashingFileOps()
        let journal = KillAwareMigrationJournal(base: MemoryMigrationJournal(), crash: crash)

        try journal.insertStarted(id: "m1", moduleID: fixture, from: 1, to: 2)
        try crash.checkpoint("afterCopy")
        _ = try journal.rows(for: fixture)
        try journal.update(id: "m1", to: .switched, errorCode: nil, launch: "launch-1")
        try journal.markConfirmed(id: "m1", launch: "launch-1")

        #expect(crash.steps == [.checkpoint("journal.insertStarted"), .checkpoint("afterCopy"), .checkpoint("journal.update.switched"), .checkpoint("journal.markConfirmed")])
        #expect(try journal.rows(for: fixture) == [ModuleMigrationRow(id: "m1", fromVersion: 1, toVersion: 2, state: .switched, switchedLaunch: "launch-1", confirmedLaunch: "launch-1")])
    }

    /// After the kill no journal write lands, and reads still return what is stored.
    @Test func afterTheKillNoJournalWriteLands() throws {
        let base = MemoryMigrationJournal()
        let crash = CrashingFileOps(killBefore: 1)
        let journal = KillAwareMigrationJournal(base: base, crash: crash)

        try journal.insertStarted(id: "m1", moduleID: fixture, from: 1, to: 2)
        #expect(throws: CrashingFileOps.Killed.self) { try journal.update(id: "m1", to: .failed, errorCode: "step_failed", launch: nil) }
        #expect(throws: CrashingFileOps.Killed.self) { try journal.markConfirmed(id: "m1", launch: "launch-1") }
        #expect(throws: CrashingFileOps.Killed.self) { try journal.insertStarted(id: "m2", moduleID: fixture, from: 1, to: 2) }

        #expect(base.all.map(\.row) == [ModuleMigrationRow(id: "m1", fromVersion: 1, toVersion: 2, state: .started, switchedLaunch: nil, confirmedLaunch: nil)])
        #expect(base.all.map(\.errorCode) == [nil])
        #expect(try journal.rows(for: fixture).map(\.state) == [.started])
    }

    // MARK: MemoryMigrationJournal keeps the SQL table's rules

    /// Like the `migration_id` primary key: a second insert under the same ID throws and changes nothing, so an update
    /// by ID always touches exactly one row.
    @Test func theMemoryJournalRejectsADuplicateMigrationID() throws {
        let journal = MemoryMigrationJournal()
        try journal.insertStarted(id: "m1", moduleID: fixture, from: 1, to: 2)

        #expect(throws: MemoryMigrationJournal.DuplicateMigrationID.self) { try journal.insertStarted(id: "m1", moduleID: ModuleID("dev.other"), from: 3, to: 4) }
        try journal.update(id: "m1", to: .failed, errorCode: "interrupted", launch: nil)

        #expect(journal.all.count == 1)
        #expect(journal.all.map(\.row) == [ModuleMigrationRow(id: "m1", fromVersion: 1, toVersion: 2, state: .failed, switchedLaunch: nil, confirmedLaunch: nil)])
        #expect(journal.all.map(\.errorCode) == ["interrupted"])
    }

    /// Like `ORDER BY started_at_ms, migration_id`: rows come back by start time, then by ID within one millisecond,
    /// whatever order they were inserted in. The migrator relies on this order (`rows.last(where:)` picks the pair).
    @Test func theMemoryJournalReturnsRowsInTheSQLOrder() throws {
        let clock = TestClock()
        let journal = MemoryMigrationJournal(nowMilliseconds: clock.now)
        clock.set(5); try journal.insertStarted(id: "01B", moduleID: fixture, from: 1, to: 2)
        clock.set(5); try journal.insertStarted(id: "01A", moduleID: fixture, from: 1, to: 2)
        clock.set(1); try journal.insertStarted(id: "01C", moduleID: fixture, from: 1, to: 2)
        clock.set(9); try journal.insertStarted(id: "00Z", moduleID: ModuleID("dev.other"), from: 1, to: 2)

        #expect(try journal.rows(for: fixture).map(\.id) == ["01C", "01A", "01B"])
        #expect(journal.all.map(\.row.id) == ["01C", "01A", "01B", "00Z"])
        #expect(journal.all.map(\.startedAtMilliseconds) == [1, 5, 5, 9])
    }

    /// Without an injected clock each insert starts one millisecond after the last, so insertion order is the SQL order.
    @Test func theMemoryJournalsDefaultClockKeepsInsertionOrder() throws {
        let journal = MemoryMigrationJournal()
        try journal.insertStarted(id: "02", moduleID: fixture, from: 1, to: 2)
        try journal.insertStarted(id: "01", moduleID: fixture, from: 1, to: 2)

        #expect(try journal.rows(for: fixture).map(\.id) == ["02", "01"])
    }

    // MARK: Through the real migrator (no production change: it already takes any journal and a fault hook)

    private func migrator(_ folder: URL, journal: any ModuleMigrationJournal, fault: @escaping @Sendable (ModuleDataMigrator.Step) throws -> Void = { _ in }) -> ModuleDataMigrator {
        var migrator = ModuleDataMigrator(
            moduleFolder: folder,
            moduleID: fixture,
            currentVersion: 2,
            migration: ModuleStorageMigration(oldestSupportedVersion: 1, migrate: { version, directory in
                try Data("v\(version + 1)".utf8).write(to: directory.appendingPathComponent("value.txt"))
            }, validate: { _ in }),
            journal: journal,
            makeID: { try ULID.new() },
            launchID: "launch-1"
        )
        migrator.fault = fault
        return migrator
    }

    private func seededModuleFolder() throws -> (root: URL, module: URL) {
        let folder = try root()
        let module = folder.appendingPathComponent("dev.fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: module.appendingPathComponent("data-v1", isDirectory: true), withIntermediateDirectories: true)
        try write("v1", module.appendingPathComponent("data-v1/value.txt"))
        return (folder, module)
    }

    /// The journal half of a kill only: a kill after the copy leaves the `started` row a real kill leaves (the catch
    /// block's `failed` update never lands), and the next start repairs it to `failed/interrupted` and migrates again.
    /// It does not prove the disk half: until the migrator's file operations go through `FileOps` (plan step 4), its catch
    /// block still removes `.migrating-<id>` with a direct `FileManager` call, which a real kill would not.
    @Test(.timeLimit(.minutes(1))) func aKillMidMigrationLeavesTheStartedRowForTheNextStartToRepair() async throws {
        let (folder, module) = try seededModuleFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = MemoryMigrationJournal()
        let crash = CrashingFileOps(killBefore: 2)

        await #expect(throws: (any Error).self) {
            _ = try await migrator(module, journal: KillAwareMigrationJournal(base: base, crash: crash), fault: { try crash.checkpoint("\($0)") }).prepare()
        }
        #expect(crash.steps == [.checkpoint("journal.insertStarted"), .checkpoint("afterStartedRow")])
        #expect(crash.blocked == [.checkpoint("afterCopy"), .checkpoint("journal.update.failed")])
        #expect(try base.rows(for: fixture).map(\.state) == [.started])

        // Relaunch: a fresh migrator on the same disk and journal.
        let active = try await migrator(module, journal: base).prepare()
        #expect(active.lastPathComponent == "data-v2")
        #expect(base.all.map(\.row.state) == [.failed, .switched])
        #expect(base.all.first?.errorCode == "interrupted")
    }

    /// The control: the same point as a plain failure (the hook throws, nothing is killed) records `failed/step_failed`
    /// through the catch block. Without the kill-aware journal, a sweep could never tell the two apart.
    @Test(.timeLimit(.minutes(1))) func aPlainFailureAtTheSamePointRecordsFailed() async throws {
        let (folder, module) = try seededModuleFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = MemoryMigrationJournal()
        struct Failed: Error {}

        await #expect(throws: (any Error).self) {
            _ = try await migrator(module, journal: base, fault: { if case .afterCopy = $0 { throw Failed() } }).prepare()
        }
        #expect(base.all.map(\.row.state) == [.failed])
        #expect(base.all.first?.errorCode == "step_failed")
    }

    /// A clean run through the double records every journal write and hook in order: the numbering an exhaustive migrator
    /// sweep will walk once the migrator's file operations go through `FileOps` too.
    @Test(.timeLimit(.minutes(1))) func aCleanMigrationRecordsEveryJournalWriteAndHookInOrder() async throws {
        let (folder, module) = try seededModuleFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let crash = CrashingFileOps()

        let active = try await migrator(module, journal: KillAwareMigrationJournal(base: MemoryMigrationJournal(), crash: crash), fault: { try crash.checkpoint("\($0)") }).prepare()

        #expect(active.lastPathComponent == "data-v2")
        #expect(crash.steps.map(\.description) == [
            "checkpoint journal.insertStarted", "checkpoint afterStartedRow", "checkpoint afterCopy", "checkpoint afterSteps",
            "checkpoint afterValidate", "checkpoint afterRename", "checkpoint journal.update.switched",
        ])
    }
}

/// A clock a test sets by hand.
private final class TestClock: Sendable {
    private let value = Mutex<Int64>(0)
    func set(_ milliseconds: Int64) { value.withLock { $0 = milliseconds } }
    var now: @Sendable () -> Int64 { { [self] in value.withLock { $0 } } }
}
