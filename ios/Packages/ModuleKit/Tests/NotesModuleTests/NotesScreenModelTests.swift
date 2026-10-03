import Foundation
import Synchronization
import Testing
@testable import NotesModule

/// The screen model against the in-memory repository: list, search, sort, create, edit with a debounced save, delete.
@MainActor struct NotesScreenModelTests {
    private func opened(_ notes: [Note] = []) async throws -> InMemoryNotesRepository {
        let repository = InMemoryNotesRepository(notes: notes)
        try await repository.open()
        return repository
    }

    private static func note(_ id: String, _ body: String, updated: Int64) -> Note {
        Note(id: id, body: body, createdAtMilliseconds: updated, updatedAtMilliseconds: updated)
    }

    @Test(.timeLimit(.minutes(1))) func refreshListsByLastChangeAndFollowsTheSortAndQuery() async throws {
        let repository = try await opened([
            Self.note("01A", "Zebra facts", updated: 1),
            Self.note("01B", "apple list", updated: 3),
            Self.note("01C", "Mango\nzebra crossing", updated: 2),
        ])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory)

        await model.refresh()
        #expect(model.notes.map(\.id) == ["01B", "01C", "01A"], "Last changed first by default")

        await model.chooseSort(.title)
        await model.refresh()
        #expect(model.notes.map(\.title) == ["apple list", "Mango", "Zebra facts"])

        model.query = "zebra"
        await model.refresh()
        #expect(model.notes.map(\.id) == ["01C", "01A"])

        model.query = "  "
        await model.refresh()
        #expect(model.notes.count == 3)
        #expect(model.problem == nil)
    }

    /// The view's task runs on every build and every change, so a slow search can finish after a newer one started.
    /// Its result must not replace the newer query's.
    @Test(.timeLimit(.minutes(1))) func aResultForAnOlderQueryIsDropped() async throws {
        let repository = try await opened([Self.note("01A", "alpha", updated: 1), Self.note("01B", "beta", updated: 2)])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory)
        let reading = Mutex(false)
        await repository.hold(.read) { reading.withLock { $0 = true } }
        model.query = "alpha"
        let older = Task { await model.refresh() }
        #expect(await eventually { reading.withLock { $0 } }, "The alpha search is held mid-read")

        model.query = "beta"
        await model.refresh()
        #expect(model.notes.map(\.id) == ["01B"])
        await repository.release(.read)
        await older.value

        #expect(model.notes.map(\.id) == ["01B"], "The alpha result, answered last, was dropped")
    }

    /// The same for a read that fails after its query changed: the newer list shows, with no problem.
    @Test(.timeLimit(.minutes(1))) func aFailureForAnOlderQueryIsDropped() async throws {
        let repository = try await opened([Self.note("01B", "beta", updated: 2)])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory)
        let reading = Mutex(false)
        await repository.hold(.read) { reading.withLock { $0 = true } }
        model.query = "alpha"
        let older = Task { await model.refresh() }
        #expect(await eventually { reading.withLock { $0 } })
        model.query = "beta"
        await model.refresh()
        await repository.close() // so the held alpha read throws when it resumes
        await repository.release(.read)
        await older.value

        #expect(model.listProblem == nil)
    }

    /// ISA-69 review: a lock rebuilds the screen, which refreshes the list. A save that failed must stay on screen while
    /// its draft is still unsaved; only the list's own problem is cleared by a good read.
    @Test(.timeLimit(.minutes(1))) func aListReadDoesNotHideAFailedSave() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        let id = try #require(model.editingID)
        model.edit("Unsaved")
        try await repository.delete(id: id) // the save will find no note
        await model.flush()
        #expect(model.problem == "Could not save this note.")

        await model.refresh()

        #expect(model.hasUnsavedChanges)
        #expect(model.problem == "Could not save this note.")
    }

    @Test(.timeLimit(.minutes(1))) func createOpensAnEmptyNoteThatListsAsNewNote() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory)

        await model.create()

        let id = try #require(model.editingID)
        #expect(model.draft.isEmpty)
        #expect(model.notes.map(\.id) == [id])
        #expect(model.notes.first?.title == Note.untitled)
    }

    /// Typing waits for a pause; the pause ends, and only the latest text is written, once.
    @Test(.timeLimit(.minutes(1))) func editsAreSavedOnceAfterThePause() async throws {
        let repository = try await opened()
        let sleep = ManualSleep()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: sleep.sleep)
        await model.create()

        model.edit("H")
        model.edit("Hi")
        model.edit("Hi there")
        #expect(await eventually { sleep.sleepCount == 3 })
        #expect(await repository.writes.isEmpty, "Nothing is written while typing")
        #expect(model.hasUnsavedChanges)

        sleep.fire()

        #expect(await eventuallyAsync { await repository.writes == ["Hi there"] })
        #expect(await eventually { !model.hasUnsavedChanges })
        #expect(model.notes.first?.title == "Hi there", "The list shows the saved title")
    }

    @Test(.timeLimit(.minutes(1))) func flushWritesAtOnceAndIsSafeToRepeat() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("Draft")

        await model.flush()
        await model.flush()

        #expect(await repository.writes == ["Draft"])
        #expect(!model.hasUnsavedChanges)
    }

    /// Two saves close together are written in order, so the older text never lands last.
    @Test(.timeLimit(.minutes(1))) func writesHappenInOrder() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        let started = Mutex(false)
        await repository.hold(.write) { started.withLock { $0 = true } }

        model.edit("first")
        let firstFlush = Task { await model.flush() }
        #expect(await eventually { started.withLock { $0 } })
        model.edit("second")
        let secondFlush = Task { await model.flush() }
        await repository.release(.write)
        await firstFlush.value
        await secondFlush.value

        #expect(await repository.writes == ["first", "second"])
        #expect(try await repository.note(id: try #require(model.editingID))?.body == "second")
    }

    @Test(.timeLimit(.minutes(1))) func openingAnotherNoteSavesTheOpenOneFirst() async throws {
        let repository = try await opened([Self.note("01A", "Old", updated: 1)])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        let created = try #require(model.editingID)
        model.edit("Unsaved words")

        await model.open("01A")

        #expect(model.editingID == "01A")
        #expect(model.draft == "Old")
        #expect(try await repository.note(id: created)?.body == "Unsaved words")
    }

    @Test(.timeLimit(.minutes(1))) func closingTheEditorSavesAndReturnsToTheList() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("Keep me")

        await model.closeEditor()

        #expect(model.editingID == nil)
        #expect(model.notes.map(\.title) == ["Keep me"])
    }

    /// A save that fails keeps the editor and the draft, so the words aren't lost, and says so without the text.
    @Test(.timeLimit(.minutes(1))) func aFailedSaveKeepsTheEditorOpenWithTheDraft() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        let id = try #require(model.editingID)
        model.edit("Precious words")
        try await repository.delete(id: id) // the save will find no note

        await model.closeEditor()

        #expect(model.editingID == id)
        #expect(model.draft == "Precious words")
        #expect(model.problem == "Could not save this note.")
    }

    @Test(.timeLimit(.minutes(1))) func deletingTheOpenNoteDropsItsDraftAndReturnsToTheList() async throws {
        let repository = try await opened([Self.note("01A", "Other", updated: 1)])
        let sleep = ManualSleep()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: sleep.sleep)
        await model.refresh()
        await model.create()
        let id = try #require(model.editingID)
        model.edit("never saved")
        let deleting = Mutex(false)
        await repository.hold(.delete) { deleting.withLock { $0 = true } }

        let delete = Task { await model.delete(id) }
        #expect(await eventually { deleting.withLock { $0 } })
        // The debounce ends while the delete is under way and the note still exists. Its save was cancelled, so it
        // must not write the draft into a note the user is deleting.
        sleep.fire()
        try await Task.sleep(for: .milliseconds(50))
        await repository.release(.delete)
        await delete.value

        #expect(model.editingID == nil)
        #expect(model.notes.map(\.id) == ["01A"])
        #expect(try await repository.note(id: id) == nil)
        #expect(await repository.writes.isEmpty)
    }

    /// A delete that fails leaves the note and its unsaved draft, so the save it cancelled is scheduled again.
    @Test(.timeLimit(.minutes(1))) func aFailedDeleteStillSavesTheDraft() async throws {
        let repository = try await opened()
        let sleep = ManualSleep()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: sleep.sleep)
        await model.create()
        let id = try #require(model.editingID)
        model.edit("keep these words")
        await repository.setDeletesFail(true)

        await model.delete(id)

        #expect(model.problem == "Could not delete that note.")
        #expect(model.editingID == id)
        #expect(await eventually { sleep.sleepCount == 2 }, "The save was scheduled again")
        sleep.fire()
        #expect(await eventuallyAsync { await repository.writes == ["keep these words"] })
    }

    /// `open` and `create` wait on the store; a draft typed meanwhile must not be replaced by the note they fetch.
    @Test(.timeLimit(.minutes(1))) func openingNeverReplacesADraftTypedWhileItWaited() async throws {
        let repository = try await opened([Self.note("01A", "Other", updated: 1)])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        let id = try #require(model.editingID)
        let reading = Mutex(false)
        await repository.hold(.read) { reading.withLock { $0 = true } }
        let opening = Task { await model.open("01A") }
        #expect(await eventually { reading.withLock { $0 } }, "open is waiting for the note")
        model.edit("typed meanwhile")
        await repository.release(.read)
        await opening.value

        #expect(model.editingID == id)
        #expect(model.draft == "typed meanwhile")
    }

    @Test(.timeLimit(.minutes(1))) func openingADeletedNoteSaysSoAndRefreshes() async throws {
        let repository = try await opened([Self.note("01A", "Gone soon", updated: 1)])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory)
        await model.refresh()
        try await repository.delete(id: "01A")

        await model.open("01A")

        #expect(model.editingID == nil)
        #expect(model.notes.isEmpty)
        #expect(model.problem == "That note was deleted.")
    }

    /// After `close()` (the module's stop), nothing is written: not the waiting save, not a flush, not an edit.
    @Test(.timeLimit(.minutes(1))) func afterCloseNothingIsWritten() async throws {
        let repository = try await opened()
        let sleep = ManualSleep()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: sleep.sleep)
        await model.create()
        model.edit("queued")

        model.close()
        sleep.fire()
        model.edit("after close")
        await model.flush()
        await model.create()

        try await Task.sleep(for: .milliseconds(20))
        #expect(await repository.writes.isEmpty)
        #expect(model.draft == "queued")
        #expect(try await repository.list(sortedBy: .updated).count == 1, "No second note")
    }

    // MARK: Pinning (ISA-73)

    /// Pinning moves the note to the top at once, in either order; unpinning puts it back in its place.
    @Test(.timeLimit(.minutes(1))) func pinningMovesANoteFirstUnderBothOrdersAndUnpinningPutsItBack() async throws {
        let repository = try await opened([
            Self.note("01A", "Apple", updated: 1),
            Self.note("01B", "Banana", updated: 3),
            Self.note("01C", "Cherry", updated: 2),
        ])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory)
        await model.refresh()
        #expect(model.notes.map(\.id) == ["01B", "01C", "01A"])

        await model.setPinned(id: "01A", to: true)
        #expect(model.notes.map(\.id) == ["01A", "01B", "01C"], "Shown first without waiting for a refresh")
        #expect(model.notes.first?.pinned == true)
        #expect(try await repository.note(id: "01A")?.pinned == true, "Saved")

        await model.chooseSort(.title)
        await model.refresh()
        await model.setPinned(id: "01C", to: true)
        #expect(model.notes.map(\.id) == ["01A", "01C", "01B"], "Pinned first, by title among themselves")

        await model.setPinned(id: "01A", to: false)
        #expect(model.notes.map(\.id) == ["01C", "01A", "01B"])
        #expect(model.problem == nil)
    }

    /// Editing a pinned note keeps it pinned and at the top.
    @Test(.timeLimit(.minutes(1))) func anEditedPinnedNoteStaysPinnedAndFirst() async throws {
        let repository = try await opened([Self.note("01A", "Old", updated: 1), Self.note("01B", "New", updated: 2)])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.refresh()
        await model.setPinned(id: "01A", to: true)

        await model.open("01A")
        model.edit("Old, edited")
        await model.closeEditor()

        #expect(model.notes.map(\.id) == ["01A", "01B"])
        #expect(model.notes.first?.pinned == true)
        #expect(try await repository.note(id: "01A")?.pinned == true)
    }

    /// A pin that can't be saved says so, without details, and the list keeps the order that is saved.
    @Test(.timeLimit(.minutes(1))) func aPinThatFailsSaysSoAndLeavesTheListAsSaved() async throws {
        let repository = try await opened([Self.note("01A", "Apple", updated: 1), Self.note("01B", "Banana", updated: 2)])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory)
        await model.refresh()

        await model.setPinned(id: "01Z", to: true) // gone meanwhile
        #expect(model.problem == "Could not pin that note.")
        #expect(model.notes.map(\.id) == ["01B", "01A"])

        await model.setPinned(id: "01A", to: true)
        #expect(model.problem == nil, "The next pin that works clears it")
        await repository.close()
        await model.setPinned(id: "01A", to: false)
        #expect(model.problem == "Could not unpin that note.")
        #expect(model.notes.first?.pinned == true, "Still shown pinned, as saved")
    }

    /// After `close()` (the module's stop), a pin writes nothing.
    @Test(.timeLimit(.minutes(1))) func afterCloseAPinWritesNothing() async throws {
        let repository = try await opened([Self.note("01A", "Apple", updated: 1)])
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory)
        model.close()

        await model.setPinned(id: "01A", to: true)

        #expect(try await repository.note(id: "01A")?.pinned == false)
    }

    @Test(.timeLimit(.minutes(1))) func aListThatCantBeReadSaysSoWithoutDetails() async throws {
        let repository = InMemoryNotesRepository() // never opened
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory)

        await model.refresh()

        #expect(model.problem == "Could not read your notes.")
        #expect(model.notes.isEmpty)
    }
}
