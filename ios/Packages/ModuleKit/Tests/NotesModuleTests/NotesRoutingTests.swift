import Foundation
import Testing
import ModuleKit
@testable import NotesModule

/// `note:<ulid>` destinations (ISA-72): which ones Notes accepts, and what the screen does when opened at one.
@MainActor struct NotesRoutingTests {
    private static let a = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    private static let b = "01BX5ZZKBKACTAV9WEVGEMMVRZ"

    /// A screen model over notes A ("Alpha") and B ("Beta"). Its debounce never ends on its own, so a draft is written
    /// only when something flushes it (opening another note does).
    private func screen() async throws -> (model: NotesScreenModel, repository: InMemoryNotesRepository) {
        let repository = InMemoryNotesRepository(notes: [
            Note(id: Self.a, body: "Alpha", createdAtMilliseconds: 1, updatedAtMilliseconds: 1),
            Note(id: Self.b, body: "Beta", createdAtMilliseconds: 2, updatedAtMilliseconds: 2),
        ])
        try await repository.open()
        return (NotesScreenModel(repository: repository, shell: .ignored, settings: .inMemory, sleep: ManualSleep().sleep), repository)
    }

    private func module() throws -> NotesModule {
        NotesModule(context: try TestServices().context(), repository: InMemoryNotesRepository())
    }

    @Test func aDestinationIsNoteThenTheID() {
        #expect(NoteDestination.make(noteID: Self.a) == "note:\(Self.a)")
        #expect(NoteDestination.noteID(from: "note:\(Self.a)") == Self.a)
    }

    /// The repo's ULID rule: case is normalized at the input boundary, so a lowercase ID is the same note.
    @Test func aLowercaseIDIsAcceptedAndNormalizedToUppercase() throws {
        let lower = "note:\(Self.a.lowercased())"
        #expect(NoteDestination.noteID(from: lower) == Self.a)
        #expect(try module().accepts(destination: lower))
    }

    /// `accepts` can't read the file (it is synchronous, on the main actor), so it checks the shape only; anything else
    /// opens Notes at its root.
    @Test(arguments: [
        "",
        "note:",
        "note:xyz",
        "count",
        "NOTE:01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "note: 01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "note:01ARZ3NDEKTSV4RRFFQ69G5FAV ",
        "note:01ARZ3NDEKTSV4RRFFQ69G5FA",
        "note:01ARZ3NDEKTSV4RRFFQ69G5FAVX",
        // Over 128 bits: a first character above 7.
        "note:81ARZ3NDEKTSV4RRFFQ69G5FAV",
        // Not in Crockford's alphabet.
        "note:01ARZ3NDEKTSV4RRFFQ69G5FAU",
        "notes:01ARZ3NDEKTSV4RRFFQ69G5FAV",
        // Only ASCII is folded: a long s would uppercase to a valid `S`.
        "note:01ARZ3NDEKT\u{017F}V4RRFFQ69G5FAV",
    ])
    func aMalformedDestinationIsRefused(_ destination: String) throws {
        #expect(NoteDestination.noteID(from: destination) == nil)
        #expect(try module().accepts(destination: destination) == false)
    }

    @Test func aWellFormedIDIsAcceptedEvenIfNoSuchNoteExists() throws {
        #expect(try module().accepts(destination: "note:\(Self.b)"))
    }

    @Test(.timeLimit(.minutes(1))) func followingADestinationOpensThatNote() async throws {
        let (model, _) = try await screen()

        await model.follow(destination: "note:\(Self.b)")

        #expect(model.editingID == Self.b)
        #expect(model.draft == "Beta")
        #expect(model.problem == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aLowercaseDestinationOpensTheSameNote() async throws {
        let (model, _) = try await screen()

        await model.follow(destination: "note:\(Self.b.lowercased())")

        #expect(model.editingID == Self.b)
    }

    /// A note deleted since the destination was made: the screen says so and stays at the list.
    @Test(.timeLimit(.minutes(1))) func anUnknownNoteSaysItWasDeletedAndStaysAtTheList() async throws {
        let (model, _) = try await screen()

        await model.follow(destination: "note:01H00000000000000000000000")

        #expect(model.editingID == nil)
        #expect(model.problem == "That note was deleted.")
        #expect(model.notes.count == 2, "The list was read again")
    }

    @Test(.timeLimit(.minutes(1))) func aMalformedDestinationIsIgnoredByTheScreen() async throws {
        let (model, _) = try await screen()

        await model.follow(destination: "note:nope")

        #expect(model.editingID == nil)
        #expect(model.problem == nil)
    }

    /// Regression (ISA-72 review): "followed once" compared the raw text, so `note:<lowercase>` then `note:<UPPERCASE>`
    /// (the same note) opened it a second time after the user had left it. It compares the normalized ID now.
    @Test(.timeLimit(.minutes(1))) func theSameNoteInAnotherCaseIsFollowedOnce() async throws {
        let (model, _) = try await screen()
        await model.follow(destination: "note:\(Self.a.lowercased())")
        #expect(model.editingID == Self.a)
        await model.closeEditor()

        await model.follow(destination: "note:\(Self.a)")

        #expect(model.editingID == nil, "Already followed; the user stays at the list")
    }

    /// The shell keeps the destination for as long as the screen is open, and a lock rebuilds the screen with it, so the
    /// same destination comes again. It is followed once: the user who went back to the list stays there. An opening
    /// with no destination (from Home) forgets it, so a later route to the same note opens it again.
    @Test(.timeLimit(.minutes(1))) func theSameDestinationIsFollowedOnceUntilAnOpeningWithoutOne() async throws {
        let (model, _) = try await screen()
        let destination = "note:\(Self.a)"
        await model.follow(destination: destination)
        #expect(model.editingID == Self.a)
        await model.closeEditor()

        await model.follow(destination: destination) // a lock's rebuild
        #expect(model.editingID == nil)

        await model.follow(destination: nil) // opened from Home
        await model.follow(destination: destination) // a new route to the same note
        #expect(model.editingID == Self.a)
    }

    /// Routing to another note while one has an unsaved draft: the draft is written first, then the target opens.
    @Test(.timeLimit(.minutes(1))) func anUnsavedDraftIsSavedBeforeTheRouteOpensAnotherNote() async throws {
        let (model, repository) = try await screen()
        await model.open(Self.a)
        model.edit("Alpha, edited")

        await model.follow(destination: "note:\(Self.b)")

        #expect(model.editingID == Self.b)
        #expect(await repository.writes == ["Alpha, edited"])
        #expect(try await repository.note(id: Self.a)?.body == "Alpha, edited")
    }

    /// If that save fails, the route is dropped: the editor stays on the unsaved draft, with the discard offer, so
    /// nothing typed is lost.
    @Test(.timeLimit(.minutes(1))) func aDraftThatCantBeSavedKeepsTheEditorAndTheRouteIsDropped() async throws {
        let (model, repository) = try await screen()
        await model.open(Self.a)
        model.edit("Alpha, edited")
        await repository.setWritesFail(true)

        await model.follow(destination: "note:\(Self.b)")

        #expect(model.editingID == Self.a)
        #expect(model.draft == "Alpha, edited")
        #expect(model.problem == "Could not save this note.")
        #expect(model.canDiscardChanges)
    }

    /// A destination naming the note already open leaves it as it is, unsaved typing included.
    @Test(.timeLimit(.minutes(1))) func aDestinationForTheOpenNoteLeavesItAlone() async throws {
        let (model, repository) = try await screen()
        await model.open(Self.a)
        model.edit("Alpha, typing")

        await model.follow(destination: "note:\(Self.a)")

        #expect(model.editingID == Self.a)
        #expect(model.draft == "Alpha, typing")
        #expect(await repository.writes.isEmpty, "Nothing was forced to save")
    }

    /// After the model is closed (its session was replaced, or Notes stopped), a destination does nothing.
    @Test(.timeLimit(.minutes(1))) func aClosedModelIgnoresADestination() async throws {
        let (model, _) = try await screen()
        model.close()

        await model.follow(destination: "note:\(Self.a)")

        #expect(model.editingID == nil)
    }
}
