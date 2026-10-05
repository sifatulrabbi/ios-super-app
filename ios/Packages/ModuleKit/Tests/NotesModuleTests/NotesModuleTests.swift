import Foundation
import GRDB
import Synchronization
import Testing
import ModuleKit
import ModuleHost
@testable import NotesModule

/// The AUTHORING.md checklist for Notes, on a real `ModuleHost` and real files where it matters.
@MainActor struct NotesModuleTests {
    /// The same entry the app adds to `AppModules.entries`.
    private let entry = ModuleEntry(descriptor: NotesModule.descriptor, storageMigration: NotesModule.storageMigration, cleanupExternalData: nil) { NotesModule(context: $0) }
    private let id = NotesModule.descriptor.id

    @Test func descriptorPassesRegistryChecks() throws {
        let registry = try ModuleRegistry([entry])
        #expect(registry.descriptors == [NotesModule.descriptor])
        #expect(id == ModuleID("core.notes") && id.isValid)
        #expect(NotesModule.descriptor.displayName == "Notes")
        #expect(NotesModule.descriptor.storageSchemaVersion == 2)
        #expect(NotesModule.descriptor.enabledByDefault)
    }

    @Test(.timeLimit(.minutes(1))) func aRealHostStartsItToReadyOnAnEmptyRoot() async throws {
        let folder = try TemporaryFolder()
        let workspace = TestWorkspace(root: folder.url)
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: workspace)

        #expect(await eventually { host.health(id) == .ready })
        #expect(FileManager.default.fileExists(atPath: workspace.folder(for: NotesModule.descriptor).appendingPathComponent(NotesSchema.fileName).path))
        await host.stopAll()
    }

    @Test(.timeLimit(.minutes(1))) func startsWithoutPromptingOrPosting() async throws {
        let services = try TestServices()
        let module = NotesModule(context: services.context())
        try await module.start()
        await module.stop()

        #expect(services.permissions.promptCount == 0)
        #expect(services.notifications.postCount == 0)
    }

    /// Unreadable data, or a file whose `user_version` isn't this build's, fails the start and is left byte for byte.
    @Test(.timeLimit(.minutes(1))) func aFileFromAnotherSchemaVersionFailsTheStartWithoutBeingRewritten() async throws {
        let services = try TestServices()
        let file = services.folder.notesFile
        let queue = try DatabaseQueue(path: file.path)
        try await queue.write { db in
            try db.execute(sql: "CREATE TABLE notes (id TEXT PRIMARY KEY NOT NULL, body TEXT NOT NULL, created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, pinned INTEGER NOT NULL DEFAULT 0, color TEXT)")
            try db.execute(sql: "INSERT INTO notes VALUES ('01ARZ3NDEKTSV4RRFFQ69G5FAV', 'from the future', 1, 1, 1, 'red')")
            try db.execute(sql: "PRAGMA user_version = 3")
        }
        try queue.close()
        let before = try Data(contentsOf: file)
        let module = NotesModule(context: services.context())

        await #expect(throws: NotesRepositoryError.unsupportedSchema(found: 3)) { try await module.start() }
        await module.stop()

        #expect(try Data(contentsOf: file) == before)
    }

    @Test(.timeLimit(.minutes(1))) func unreadableDataFailsTheStartWithoutBeingRewritten() async throws {
        let services = try TestServices()
        let garbage = Data(String(repeating: "not sqlite ", count: 200).utf8)
        try garbage.write(to: services.folder.notesFile)

        await #expect(throws: (any Error).self) { try await NotesModule(context: services.context()).start() }

        #expect(try Data(contentsOf: services.folder.notesFile) == garbage)
    }

    /// A failed start shows on Home with Retry, and the file stays as it was.
    @Test(.timeLimit(.minutes(1))) func aRealHostReportsAFailedStartForAnotherSchemaVersion() async throws {
        let folder = try TemporaryFolder()
        let workspace = TestWorkspace(root: folder.url)
        let root = try await workspace.storageRoot(for: NotesModule.descriptor)
        let queue = try DatabaseQueue(path: root.appendingPathComponent(NotesSchema.fileName).path)
        try await queue.write { db in
            try db.execute(sql: "CREATE TABLE notes (id TEXT PRIMARY KEY NOT NULL)")
            try db.execute(sql: "PRAGMA user_version = 7")
        }
        try queue.close()
        let host = ModuleHost(registry: try ModuleRegistry([entry]))

        await host.start(in: workspace)

        #expect(await eventually { if case .failed = host.health(id) { true } else { false } })
        await host.stopAll()
    }

    /// The checklist's "settings from a newer build": the start fails with the shell's settings error and the saved row
    /// is left exactly as it was, for the newer build to read again.
    @Test(.timeLimit(.minutes(1))) func settingsFromANewerBuildFailTheStartAndStayUntouched() async throws {
        let newer = newerBuildNotesSettings
        let services = try TestServices(settings: MemorySettingsStorage(newer))
        let module = NotesModule(context: services.context(), repository: InMemoryNotesRepository())

        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: newer.schemaVersion, expected: NotesSettings.schemaVersion)) {
            try await module.start()
        }
        await module.stop()

        #expect(services.settingsStorage.current == newer)
    }

    /// The same on a real host: the tile shows the settings failure, and the row stays as it was.
    @Test(.timeLimit(.minutes(1))) func aRealHostReportsSettingsFromANewerBuild() async throws {
        let folder = try TemporaryFolder()
        let workspace = TestWorkspace(root: folder.url)
        let newer = newerBuildNotesSettings
        try await workspace.settings.save(newer)
        let host = ModuleHost(registry: try ModuleRegistry([entry]))

        await host.start(in: workspace)

        #expect(await eventually { if case .failed = host.health(id) { true } else { false } })
        #expect(workspace.settings.current == newer)
        await host.stopAll()
    }

    /// Saved settings that don't decode (a hand-edited row, say) fail the start and are left as they were.
    @Test(.timeLimit(.minutes(1))) func unreadableSettingsFailTheStartAndStayUntouched() async throws {
        let garbled = StoredModuleSettings(schemaVersion: NotesSettings.schemaVersion, payload: Data(#"{"sortOrder":"shuffle","showPreview":true}"#.utf8))
        let services = try TestServices(settings: MemorySettingsStorage(garbled))
        let module = NotesModule(context: services.context(), repository: InMemoryNotesRepository())

        await #expect(throws: ModuleSettingsError.unreadable) { try await module.start() }
        await module.stop()

        #expect(services.settingsStorage.current == garbled)
    }

    /// The module's own model (no test `makeModel`) follows the module's settings, so a change saved from Settings > Notes
    /// reaches the open list.
    @Test(.timeLimit(.minutes(1))) func theScreenModelFollowsTheModulesSettings() async throws {
        let services = try TestServices()
        let module = NotesModule(context: services.context(), repository: InMemoryNotesRepository())
        try await module.start()
        let model = module.screen.model(for: ModuleSession(id: "s1"))
        let following = Task { await model.followSettings() }
        #expect(await eventually { model.settingsFollowers == 1 })

        try await services.settings.set(NotesSettings.Value(sortOrder: .title, showPreview: false), for: NotesSettings.self)

        #expect(await eventually { model.sort == .title && !model.showPreview })
        following.cancel()
        await following.value
        await module.stop()
    }

    /// Settings > Notes is the module's settings screen, built from the module's own settings.
    @Test(.timeLimit(.minutes(1))) func theModuleShowsItsSettingsInTheShellsSettings() async throws {
        let services = try TestServices()
        let module = NotesModule(context: services.context(), repository: InMemoryNotesRepository())
        let settingsUI = try #require(module as Any as? ShellModuleSettingsUI)
        _ = settingsUI.makeSettingsView()
        // Building the screen reads nothing and writes nothing: its model loads when it appears.
        #expect(services.settingsStorage.current == nil)
    }

    @Test(.timeLimit(.minutes(1))) func stopIsSafeWithoutAStartAndWhenRepeated() async throws {
        let services = try TestServices()
        let module = NotesModule(context: services.context())
        await module.stop()
        await module.stop()
        #expect(!FileManager.default.fileExists(atPath: services.folder.notesFile.path), "Nothing was opened or created")
    }

    @Test(.timeLimit(.minutes(1))) func stopIsSafeAfterAFailedStart() async throws {
        let services = try TestServices()
        try Data("garbage".utf8).write(to: services.folder.notesFile)
        let module = NotesModule(context: services.context())

        await #expect(throws: (any Error).self) { try await module.start() }
        await module.stop()
    }

    /// Hooks may come in any order, back to back, before a start: none may throw, trap, or create data.
    @Test(.timeLimit(.minutes(1))) func lifecycleHooksAreSafeInAnyOrderAndWhenRepeated() async throws {
        let services = try TestServices()
        let module = NotesModule(context: services.context())
        await module.appDidEnterBackground()
        await module.appWillEnterForeground()
        await module.didReceiveMemoryWarning()
        await module.sessionDidClose("never-opened")
        #expect(!FileManager.default.fileExists(atPath: services.folder.notesFile.path))

        try await module.start()
        await module.appDidEnterBackground()
        await module.appDidEnterBackground()
        await module.appWillEnterForeground()
        await module.didReceiveMemoryWarning()
        await module.sessionDidClose("never-opened")
        await module.sessionDidClose("never-opened")
        await module.stop()
        await module.appDidEnterBackground()
        await module.sessionDidClose("never-opened")
    }

    @Test(.timeLimit(.minutes(1))) func aRealHostDeliversLifecycleEventsAndTheModuleStaysReady() async throws {
        let folder = try TemporaryFolder()
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: TestWorkspace(root: folder.url))
        #expect(await eventually { host.health(id) == .ready })

        await host.deliver(.didEnterBackground)
        await host.deliver(.willEnterForeground)
        await host.deliver(.didReceiveMemoryWarning)

        #expect(host.health(id) == .ready)
        await host.stopAll()
    }

    /// The screen model lives in the instance: building the screen again (every PIN lock does) hands the view the same
    /// model with its draft, its loading is safe to repeat, and a stop lets it go.
    @Test(.timeLimit(.minutes(1))) func rebuildingTheScreenKeepsTheModelAndItsDraftAndStopLetsItGo() async throws {
        let folder = try TemporaryFolder()
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: TestWorkspace(root: folder.url))
        #expect(await eventually { host.health(id) == .ready })
        let module = try #require(host.module(id) as? NotesModule)
        await host.open(id)
        let session = try #require(host.session(for: id))

        _ = module.makeRootView(session: session)
        let model = try #require(module.screen.current)
        await model.refresh()
        await model.create()
        model.edit("Typed before the lock")
        // What a lock does: the shell asks for the screen again, and its task refreshes again.
        _ = module.makeRootView(session: session)
        await module.screen.model(for: session).refresh()
        await module.screen.model(for: session).refresh()

        #expect(module.screen.current === model)
        #expect(model.draft == "Typed before the lock")
        #expect(model.editingID != nil)

        await host.stopAll()
        #expect(module.screen.current == nil)
    }

    /// The background hook writes the draft now: iOS may end the app without another call.
    @Test(.timeLimit(.minutes(1))) func goingToTheBackgroundSavesTheDraftAtOnce() async throws {
        let services = try TestServices()
        let repository = InMemoryNotesRepository()
        let module = NotesModule(context: services.context(), repository: repository) { NotesScreenModel(repository: $0, shell: $1, settings: $2, sleep: ManualSleep().sleep) }
        try await module.start()
        let model = module.screen.model(for: ModuleSession(id: "s1"))
        await model.create()
        model.edit("Before the background")

        await module.appDidEnterBackground()

        #expect(await repository.writes == ["Before the background"])
        await module.stop()
    }

    /// A stop while a save waits for its pause: the draft is written during the stop, before the file closes, and nothing
    /// is written after it (the waiting save finds the model closed, and the store refuses writes once closed).
    @Test(.timeLimit(.minutes(1))) func stopWhileASaveIsQueuedSavesOnceAndWritesNothingAfter() async throws {
        let services = try TestServices()
        let repository = InMemoryNotesRepository()
        let sleep = ManualSleep()
        let module = NotesModule(context: services.context(), repository: repository) { NotesScreenModel(repository: $0, shell: $1, settings: $2, sleep: sleep.sleep) }
        try await module.start()
        let model = module.screen.model(for: ModuleSession(id: "s1"))
        await model.create()
        model.edit("Queued words")
        #expect(await eventually { sleep.sleepCount == 1 })

        await module.stop()
        #expect(await repository.writes == ["Queued words"])
        #expect(await repository.isClosed)

        sleep.fire()
        model.edit("After the stop")
        await model.flush()
        try await Task.sleep(for: .milliseconds(20))
        #expect(await repository.writes == ["Queued words"], "No write after the stop")
        #expect(module.screen.current == nil)
    }

    /// A write already under way when the stop comes finishes before the store closes: the stop waits for it.
    @Test(.timeLimit(.minutes(1))) func aWriteUnderWayWhenTheStopComesFinishesBeforeTheClose() async throws {
        let services = try TestServices()
        let repository = InMemoryNotesRepository()
        let module = NotesModule(context: services.context(), repository: repository) { NotesScreenModel(repository: $0, shell: $1, settings: $2, sleep: ManualSleep().sleep) }
        try await module.start()
        let model = module.screen.model(for: ModuleSession(id: "s1"))
        await model.create()
        model.edit("Mid-flight")
        let writing = Mutex(false)
        await repository.hold(.write) { writing.withLock { $0 = true } }
        let flushing = Task { await model.flush() }
        #expect(await eventually { writing.withLock { $0 } })

        let stopping = Task { await module.stop() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await !repository.isClosed, "The stop waits for the write in progress")
        await repository.release(.write)
        await flushing.value
        await stopping.value

        #expect(await repository.writes == ["Mid-flight"])
        #expect(await repository.isClosed)
    }

    /// The same on the real SQLite store: the draft queued behind its debounce is written by the stop, and the file is
    /// unchanged by anything after the stop; the store itself refuses writes once stopped.
    @Test(.timeLimit(.minutes(1))) func stopWithAQueuedSaveOnRealFilesLeavesTheFileUnchangedAfterwards() async throws {
        let services = try TestServices()
        let sleep = ManualSleep()
        let module = NotesModule(context: services.context(), repository: SQLiteNotesRepository(directory: services.root)) { NotesScreenModel(repository: $0, shell: $1, settings: $2, sleep: sleep.sleep) }
        try await module.start()
        let model = module.screen.model(for: ModuleSession(id: "s1"))
        await model.create()
        let noteID = try #require(model.editingID)
        model.edit("Saved by the stop")

        await module.stop()
        let afterStop = try Data(contentsOf: services.folder.notesFile)
        sleep.fire()
        model.edit("Too late")
        await model.flush()
        try await Task.sleep(for: .milliseconds(20))

        await #expect(throws: NotesRepositoryError.closed) { try await module.repository.create(body: "Direct write") }
        #expect(try Data(contentsOf: services.folder.notesFile) == afterStop)
        let reopened = SQLiteNotesRepository(directory: services.root)
        try await reopened.open()
        #expect(try await reopened.note(id: noteID)?.body == "Saved by the stop")
        await reopened.close()
    }

    /// ISA-69 review: a new session (the old one closed in Recents) replaces the model. The old model writes its draft
    /// and closes as it goes, so the words typed in the last pause aren't lost, and its own debounce never writes again.
    @Test(.timeLimit(.minutes(1))) func aNewSessionSavesTheOldSessionsDraftExactlyOnce() async throws {
        let services = try TestServices()
        let repository = InMemoryNotesRepository()
        let sleep = ManualSleep()
        let module = NotesModule(context: services.context(), repository: repository) { NotesScreenModel(repository: $0, shell: $1, settings: $2, sleep: sleep.sleep) }
        try await module.start()
        let old = module.screen.model(for: ModuleSession(id: "s1"))
        await old.create()
        old.edit("Typed just before closing")
        #expect(await eventually { sleep.sleepCount == 1 })

        let fresh = module.screen.model(for: ModuleSession(id: "s2"))
        #expect(fresh !== old)
        #expect(await eventuallyAsync { await repository.writes == ["Typed just before closing"] })
        // ISA-84: wait for `willDrop` to finish, not only its write. It closes the model after the write lands, and an
        // edit in that gap scheduled a second write (failed about 1 run in 16).
        #expect(await eventually { old.closed })
        sleep.fire()
        old.edit("After it was let go")
        await old.flush()
        try await Task.sleep(for: .milliseconds(20))

        #expect(await repository.writes == ["Typed just before closing"], "Exactly one write")
        await module.stop()
    }

    /// ISA-84: a session closed from Recents is let go right then: the shell's `sessionDidClose` runs the model's
    /// `willDrop`, which writes the draft still waiting for its pause and closes the model, without waiting for the next
    /// open or the module's stop.
    @Test(.timeLimit(.minutes(1))) func aSessionClosedFromRecentsFlushesItsDraftRightThen() async throws {
        let folder = try TemporaryFolder()
        let repository = InMemoryNotesRepository()
        let sleep = ManualSleep()
        let entry = ModuleEntry(descriptor: NotesModule.descriptor, storageMigration: NotesModule.storageMigration) {
            NotesModule(context: $0, repository: repository) { NotesScreenModel(repository: $0, shell: $1, settings: $2, sleep: sleep.sleep) }
        }
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: TestWorkspace(root: folder.url))
        #expect(await eventually { host.health(id) == .ready })
        let module = try #require(host.module(id) as? NotesModule)
        await host.open(id)
        let session = try #require(host.session(for: id))
        let model = module.screen.model(for: session)
        await model.create()
        model.edit("Typed just before closing")
        #expect(await eventually { sleep.sleepCount == 1 })
        #expect(await repository.writes.isEmpty, "Still waiting for its pause")

        await host.closeSession(session.id)
        // A barrier: this hook runs after the close's in the module's lane.
        await host.deliver(.didReceiveMemoryWarning)

        #expect(await repository.writes == ["Typed just before closing"])
        #expect(model.closed, "willDrop finished before the hook returned")
        #expect(module.screen.current == nil)
        #expect(host.health(id) == .ready, "The module keeps running")
        sleep.fire()
        model.edit("After it was let go")
        await model.flush()
        #expect(await repository.writes == ["Typed just before closing"], "The closed model writes nothing more")
        await host.stopAll()
    }

    /// ISA-70: the module's own model (no test `makeModel`) reaches the context's shell, so the Recents title and full
    /// screen work in the app.
    @Test(.timeLimit(.minutes(1))) func theScreenModelUsesTheModulesShell() async throws {
        let services = try TestServices()
        let shell = RecordingShell()
        let module = NotesModule(context: services.context(shell: shell.interaction), repository: InMemoryNotesRepository())
        try await module.start()
        let model = module.screen.model(for: ModuleSession(id: "s1"))

        await model.create()
        model.toggleFullScreen()

        #expect(shell.title == "Editing: \(Note.untitled)")
        #expect(shell.isFullScreen)
        #expect(model.isFullScreen)
        await module.stop()
    }

    /// ISA-70: a model let go because a new session replaced it must never set the title, which now belongs to the new
    /// session; its last save (in `willDrop`) doesn't touch the shell either.
    @Test(.timeLimit(.minutes(1))) func aReplacedSessionsModelNeverSetsTheNewSessionsTitle() async throws {
        let services = try TestServices()
        let shell = RecordingShell()
        let repository = InMemoryNotesRepository()
        let module = NotesModule(context: services.context(shell: shell.interaction), repository: repository) { NotesScreenModel(repository: $0, shell: $1, settings: $2, sleep: ManualSleep().sleep) }
        try await module.start()
        let old = module.screen.model(for: ModuleSession(id: "s1"))
        await old.create()
        old.edit("Old session words")
        #expect(shell.title == "Editing: Old session words")

        let fresh = module.screen.model(for: ModuleSession(id: "s2"))
        await fresh.refresh()
        // The stop waits for the old model's `willDrop` (its save, then its close), which was started by the replace.
        await module.stop()
        #expect(await repository.writes == ["Old session words"], "The old model saved as it went")
        old.edit("After it was let go")
        old.toggleFullScreen()
        await old.closeEditor()

        #expect(shell.titleCalls.last == .some(nil), "The new session, at the list, has no title")
        #expect(!shell.isFullScreen)
    }

    // MARK: Accounts and Clear Data

    /// Two accounts, two workspaces, two storage roots: a note made in one never shows in the other, and is still there
    /// when the first comes back.
    @Test(.timeLimit(.minutes(1))) func aNoteInOneAccountNeverShowsInAnother() async throws {
        let folderA = try TemporaryFolder("notes-account-a")
        let folderB = try TemporaryFolder("notes-account-b")
        let accountA = TestWorkspace(workspaceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", root: folderA.url)
        let accountB = TestWorkspace(workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ", root: folderB.url)
        let host = ModuleHost(registry: try ModuleRegistry([entry]))

        await host.start(in: accountA)
        #expect(await eventually { host.health(id) == .ready })
        let modelA = try await openScreen(host)
        await modelA.create()
        modelA.edit("Account A's secret")
        await modelA.closeEditor()
        #expect(modelA.notes.map(\.title) == ["Account A's secret"])
        await host.stopAll()

        await host.start(in: accountB)
        #expect(await eventually { host.health(id) == .ready })
        let modelB = try await openScreen(host)
        await modelB.refresh()
        #expect(modelB.notes.isEmpty)
        modelB.query = "secret"
        await modelB.refresh()
        #expect(modelB.notes.isEmpty)
        await host.stopAll()

        await host.start(in: accountA)
        #expect(await eventually { host.health(id) == .ready })
        let againA = try await openScreen(host)
        await againA.refresh()
        #expect(againA.notes.map(\.title) == ["Account A's secret"])
        await host.stopAll()
    }

    /// Clear Data: the host stops Notes (which closes its file), the workspace removes the folder, and the fresh instance
    /// opens an empty store. Nothing is left under the old root, and the old instance writes nothing afterwards.
    @Test(.timeLimit(.minutes(1))) func clearDataStartsAFreshEmptyStoreAndLeavesNothingBehind() async throws {
        let folder = try TemporaryFolder()
        let workspace = TestWorkspace(root: folder.url)
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: workspace)
        #expect(await eventually { host.health(id) == .ready })
        let old = try #require(host.module(id) as? NotesModule)
        let oldModel = try await openScreen(host)
        await oldModel.create()
        oldModel.edit("Clear me")
        await oldModel.flush()

        try await host.clearData(for: id)

        #expect(await eventually { host.health(id) == .ready })
        let fresh = try #require(host.module(id) as? NotesModule)
        #expect(fresh !== old)
        let freshModel = try await openScreen(host)
        await freshModel.refresh()
        #expect(freshModel.notes.isEmpty)
        // The old instance can't write into the new store: its store refuses, and its model writes nothing.
        await #expect(throws: NotesRepositoryError.closed) { try await old.repository.create(body: "Ghost note") }
        oldModel.edit("Ghost write")
        await oldModel.flush()
        await freshModel.refresh()
        #expect(freshModel.notes.isEmpty)
        // Only the fresh store, in the current data folder; no clearing folder or journal left.
        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.modules.path) == [id.rawValue])
        #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.folder(for: NotesModule.descriptor).path) == [NotesSchema.fileName])
        await host.stopAll()
    }

    private func openScreen(_ host: ModuleHost) async throws -> NotesScreenModel {
        await host.open(id)
        let module = try #require(host.module(id) as? NotesModule)
        let session = try #require(host.session(for: id))
        _ = module.makeRootView(session: session)
        return try #require(module.screen.current)
    }
}
