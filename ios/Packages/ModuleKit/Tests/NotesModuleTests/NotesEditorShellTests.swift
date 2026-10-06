import Foundation
import Synchronization
import Testing
@testable import NotesModule

/// ISA-70: what the editor tells the shell (the Recents activity title), and "Discard changes" after a save that keeps
/// failing. ISA-86: the shell's Back inside Notes.
@MainActor struct NotesEditorShellTests {
    private func opened(_ notes: [Note] = []) async throws -> InMemoryNotesRepository {
        let repository = InMemoryNotesRepository(notes: notes)
        try await repository.open()
        return repository
    }

    private static func note(_ id: String, _ body: String, updated: Int64 = 1) -> Note {
        Note(id: id, body: body, createdAtMilliseconds: updated, updatedAtMilliseconds: updated)
    }

    // MARK: Activity title

    @Test(.timeLimit(.minutes(1))) func openingANoteShowsEditingWithItsFirstNonEmptyLineTrimmed() async throws {
        let repository = try await opened([Self.note("01A", "\n   \n  Groceries \t\nmilk")])
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: repository, shell: shell.interaction, settings: .inMemory, sleep: ManualSleep().sleep)

        await model.open("01A")

        #expect(shell.title == "Editing: Groceries")
    }

    @Test(.timeLimit(.minutes(1))) func aNewEmptyNoteIsEditingANewNote() async throws {
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: try await opened(), shell: shell.interaction, settings: .inMemory, sleep: ManualSleep().sleep)

        await model.create()

        #expect(shell.title == "Editing: \(Note.untitled)")
    }

    /// The title follows the first line as it is typed, without waiting for the save.
    @Test(.timeLimit(.minutes(1))) func theTitleFollowsTheFirstLineAsItChanges() async throws {
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: try await opened(), shell: shell.interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()

        model.edit("Plan")
        #expect(shell.title == "Editing: Plan")
        model.edit("Plan\nday one")
        #expect(shell.title == "Editing: Plan", "Only the first line names the note")
        model.edit("Trip plan\nday one")
        #expect(shell.title == "Editing: Trip plan")
        model.edit("   \nday one")
        #expect(shell.title == "Editing: day one", "A blank first line gives way to the next one with text")
    }

    /// The shell stores any length; Recents shows one row. A pasted paragraph is cut to the limit, ending in an ellipsis.
    @Test(.timeLimit(.minutes(1))) func aLongFirstLineIsCutToTheLimit() async throws {
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: try await opened(), shell: shell.interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()

        model.edit(String(repeating: "word ", count: 100))

        let title = try #require(shell.title)
        #expect(title.count <= NotesScreenModel.maxActivityTitleLength)
        #expect(title.count >= NotesScreenModel.maxActivityTitleLength - 1, "Only the space before the cut is dropped")
        #expect(title.hasPrefix("Editing: word word"))
        let unbroken = NotesScreenModel.activityTitle(editing: String(repeating: "x", count: 200))
        #expect(unbroken.count == NotesScreenModel.maxActivityTitleLength)
        #expect(title.hasSuffix("…"))
        #expect(!title.dropLast().hasSuffix(" "), "No space before the ellipsis")
        #expect(NotesScreenModel.activityTitle(editing: "Exactly fits") == "Editing: Exactly fits")
    }

    @Test(.timeLimit(.minutes(1))) func backAtTheListTheTitleIsCleared() async throws {
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: try await opened(), shell: shell.interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("Shopping")

        await model.closeEditor()

        #expect(model.editingID == nil)
        #expect(shell.titleCalls.last == .some(nil))
    }

    @Test(.timeLimit(.minutes(1))) func deletingTheOpenNoteClearsTheTitle() async throws {
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: try await opened(), shell: shell.interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("Short lived")

        await model.delete(try #require(model.editingID))

        #expect(shell.titleCalls.last == .some(nil))
    }

    /// The shell keeps the title across a relaunch, but a new model starts at the list: the screen's first refresh
    /// clears a title left from an editor the last run had open.
    @Test(.timeLimit(.minutes(1))) func theListsRefreshClearsATitleLeftFromBefore() async throws {
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: try await opened(), shell: shell.interaction, settings: .inMemory)

        await model.refresh()

        #expect(shell.titleCalls == [nil])
    }

    /// A lock rebuilds the screen, which refreshes; with a note open the title stays the note's.
    @Test(.timeLimit(.minutes(1))) func aRefreshWithANoteOpenKeepsItsTitle() async throws {
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: try await opened(), shell: shell.interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("Still here")

        await model.refresh()

        #expect(shell.title == "Editing: Still here")
    }

    /// After `close()` the model is let go (stop, or a new session replaced it); it must never set the title, which now
    /// belongs to another session or to nobody.
    @Test(.timeLimit(.minutes(1))) func afterCloseTheTitleIsNeverSet() async throws {
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: try await opened(), shell: shell.interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        let calls = shell.titleCalls

        model.close()
        model.edit("after close")
        await model.refresh()
        await model.closeEditor()
        await model.flush()

        #expect(shell.titleCalls == calls)
    }

    // MARK: The shell's Back (ISA-86)

    /// At the list, Notes is at its root, so the shell's Back goes to Home; in the editor, Back is Notes' own.
    @Test(.timeLimit(.minutes(1))) func backIsNotesOwnOnlyInTheEditor() async throws {
        let model = NotesScreenModel(repository: try await opened(), shell: RecordingShell().interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        #expect(!model.canGoBack)

        await model.create()
        #expect(model.canGoBack)
    }

    /// Back from the editor writes the draft at once (no waiting for the debounce), then shows the list.
    @Test(.timeLimit(.minutes(1))) func backFromTheEditorSavesTheDraftThenShowsTheList() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: RecordingShell().interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("Typed before Back")

        await model.goBack()

        #expect(await repository.writes == ["Typed before Back"])
        #expect(model.editingID == nil)
        #expect(!model.canGoBack)
        #expect(model.notes.map(\.body) == ["Typed before Back"], "The list shows the saved note")
    }

    /// A draft that can't be saved keeps the editor open, with its problem, so Back never loses it.
    @Test(.timeLimit(.minutes(1))) func backWithADraftThatCannotBeSavedStaysInTheEditor() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: RecordingShell().interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("Unsaved")
        await repository.setWritesFail(true)

        await model.goBack()

        #expect(model.editingID != nil)
        #expect(model.draft == "Unsaved")
        #expect(model.problem == "Could not save this note.")
        #expect(model.canGoBack)
    }

    /// The bar's New note in the editor saves the open note first, then opens a new empty one.
    @Test(.timeLimit(.minutes(1))) func newNoteFromTheEditorSavesTheOpenDraftFirst() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: RecordingShell().interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        let first = try #require(model.editingID)
        model.edit("First note")

        await model.create()

        #expect(await repository.writes == ["First note"])
        #expect(model.editingID != first)
        #expect(model.draft.isEmpty)
    }

    // MARK: Discard changes

    @Test(.timeLimit(.minutes(1))) func discardIsOfferedOnlyAfterASaveFailed() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("Typed")
        #expect(!model.canDiscardChanges, "Unsaved but no save has failed")

        await model.flush()
        #expect(!model.canDiscardChanges, "Saved")

        await repository.setWritesFail(true)
        model.edit("Typed more")
        await model.flush()
        #expect(model.problem == "Could not save this note.")
        #expect(model.canDiscardChanges)

        await repository.setWritesFail(false)
        await model.flush()
        #expect(!model.canDiscardChanges, "A save that worked takes the offer away")
        #expect(model.problem == nil)
    }

    /// Only a confirmed discard drops the draft; asked when it isn't offered, it does nothing.
    @Test(.timeLimit(.minutes(1))) func discardDoesNothingWhenNotOffered() async throws {
        let repository = try await opened([Self.note("01A", "Saved")])
        let sleep = ManualSleep()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: sleep.sleep)
        await model.open("01A")
        model.edit("Saved and more")

        await model.discardChanges()

        #expect(model.draft == "Saved and more")
        #expect(await eventually { sleep.sleepCount == 1 })
        sleep.fire()
        #expect(await eventuallyAsync { await repository.writes == ["Saved and more"] }, "The waiting save still runs")
    }

    @Test(.timeLimit(.minutes(1))) func discardRestoresTheLastSavedText() async throws {
        let repository = try await opened([Self.note("01A", "Saved text\nline two")])
        let sleep = ManualSleep()
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: repository, shell: shell.interaction, settings: .inMemory, sleep: sleep.sleep)
        await model.open("01A")
        model.edit("Changed text")
        await repository.setWritesFail(true)
        await model.flush()
        model.edit("Changed text, more")
        #expect(model.canDiscardChanges)

        await model.discardChanges()

        #expect(model.editingID == "01A", "The note stays open")
        #expect(model.draft == "Saved text\nline two")
        #expect(!model.hasUnsavedChanges)
        #expect(!model.canDiscardChanges)
        #expect(model.problem == nil)
        #expect(shell.title == "Editing: Saved text")
        // The first wait was called off by the failed flush, the second by the discard.
        #expect(await eventually { sleep.cancelledCount == 2 }, "The discarded draft's waiting save was called off")
        await repository.setWritesFail(false)
        await model.flush()
        #expect(await repository.writes.isEmpty, "Nothing of the discarded draft is written")
        #expect(try await repository.note(id: "01A")?.body == "Saved text\nline two")
    }

    /// Typing while the discard waits for a retry under way schedules a save of the draft being dropped. When the retry
    /// fails too, the discard goes ahead: that save is called off and nothing of the dropped draft is ever written.
    @Test(.timeLimit(.minutes(1))) func typingWhileTheDiscardWaitsIsDroppedAndNeverSaved() async throws {
        let repository = try await opened([Self.note("01A", "Saved")])
        let sleep = ManualSleep()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: sleep.sleep)
        await model.open("01A")
        model.edit("A")
        await repository.setWritesFail(true)
        await model.flush() // fails; calls off wait 1
        let writing = Mutex(false)
        await repository.hold(.write) { writing.withLock { $0 = true } }
        let retry = Task { await model.flush() }
        #expect(await eventually { writing.withLock { $0 } }, "The retry is held mid-write")
        model.edit("B") // wait 2
        let discard = Task { await model.discardChanges() }
        #expect(await eventually { sleep.cancelledCount == 2 }, "The discard started and called off wait 2")

        model.edit("C") // typed during the discard's wait: wait 3, a save of the draft being dropped
        #expect(await eventually { sleep.sleepCount == 3 })
        await repository.release(.write) // the retry fails too
        await retry.value
        await discard.value

        #expect(model.draft == "Saved")
        #expect(await eventually { sleep.cancelledCount == 3 }, "The save scheduled during the wait was called off")
        await repository.setWritesFail(false)
        sleep.fire()
        await model.flush()
        #expect(await repository.writes.isEmpty)
        #expect(try await repository.note(id: "01A")?.body == "Saved")
    }

    /// A note that never had text saved has nothing to go back to, so discarding closes the editor and deletes the empty
    /// note, rather than leaving a "New note" row behind.
    @Test(.timeLimit(.minutes(1))) func discardClosesANoteThatWasNeverSavedAndDeletesIt() async throws {
        let repository = try await opened()
        let shell = RecordingShell()
        let model = NotesScreenModel(repository: repository, shell: shell.interaction, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        let id = try #require(model.editingID)
        model.edit("First words")
        await repository.setWritesFail(true)
        await model.flush()
        #expect(model.discardClosesEditor)

        await model.discardChanges()

        #expect(model.editingID == nil)
        #expect(model.draft.isEmpty)
        #expect(model.problem == nil)
        #expect(shell.titleCalls.last == .some(nil))
        #expect(await repository.writes.isEmpty)
        #expect(try await repository.note(id: id) == nil, "The empty note is gone")
        #expect(!model.notes.contains { $0.id == id }, "No \"New note\" row is left in the list")
    }

    /// If the empty note can't be deleted either, the discard still closes the editor (the user chose it) and says why
    /// the empty note is still listed.
    @Test(.timeLimit(.minutes(1))) func discardingANeverSavedNoteThatCantBeDeletedStillClosesAndSaysSo() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("First words")
        await repository.setWritesFail(true)
        await model.flush()
        await repository.setDeletesFail(true)

        await model.discardChanges()

        #expect(model.editingID == nil)
        #expect(model.problem == "Could not delete that note.")
        #expect(await repository.writes.isEmpty)
    }

    /// The offer belongs to the unsaved draft, not to the message: a later problem (a failed delete) replaces "Could not
    /// save this note." on screen, and the draft still can't be saved, so Discard is still offered.
    @Test(.timeLimit(.minutes(1))) func discardStaysOfferedWhenAnotherProblemReplacesTheSaveProblem() async throws {
        let repository = try await opened()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep)
        await model.create()
        model.edit("Unsaved")
        await repository.setWritesFail(true)
        await model.flush()
        await repository.setDeletesFail(true)

        await model.delete(try #require(model.editingID))

        #expect(model.problem == "Could not delete that note.")
        #expect(model.canDiscardChanges)
    }

    /// A retry that is writing when the discard is confirmed: the discard waits for it. The retry works, so nothing is
    /// discarded, and what was typed while it wrote is kept and saved next, never dropped.
    @Test(.timeLimit(.minutes(1))) func aRetryThatSucceedsWhileTheDiscardWaitsKeepsTheTextTypedSince() async throws {
        let repository = try await opened([Self.note("01A", "Saved")])
        let sleep = ManualSleep()
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: sleep.sleep)
        await model.open("01A")
        model.edit("Typed")
        await repository.setWritesFail(true)
        await model.flush() // fails; calls off wait 1
        #expect(model.canDiscardChanges)

        await repository.setWritesFail(false)
        let writing = Mutex(false)
        await repository.hold(.write) { writing.withLock { $0 = true } }
        let retry = Task { await model.flush() }
        #expect(await eventually { writing.withLock { $0 } }, "The retry of \"Typed\" is held mid-write")
        model.edit("Typed later") // wait 2
        let discard = Task { await model.discardChanges() }
        #expect(await eventually { sleep.cancelledCount == 2 }, "The discard started and is waiting for the retry")
        await repository.release(.write)
        await retry.value
        await discard.value

        #expect(model.draft == "Typed later", "Typed after the save that worked: kept")
        #expect(!model.canDiscardChanges)
        #expect(await eventually { sleep.sleepCount == 3 }, "Its save, called off by the discard, is scheduled again")
        sleep.fire()
        #expect(await eventuallyAsync { await repository.writes == ["Typed", "Typed later"] })
    }
}
