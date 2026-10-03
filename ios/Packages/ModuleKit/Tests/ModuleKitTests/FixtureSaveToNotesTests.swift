import Foundation
import Synchronization
import Testing
import ModuleKit
@testable import ModuleHost
@testable import FixtureModule
import NotesContracts

/// The Fixture's "Save to Notes" (ISA-72), the provider-side proof of CreateNote: it calls the contract through the
/// shell's router, with a stand-in Notes, and shows the note's ID or a short problem.
@MainActor struct FixtureSaveToNotesTests {
    private func model(router: CapabilityRouter) throws -> FixtureViewModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let context = ModuleContext.forTests(id: FixtureModule.descriptor.id, root: root, router: router)
        return FixtureViewModel(counter: FixtureCounter(file: root.appendingPathComponent("counter.json")), context: context)
    }

    final class Inputs: Sendable {
        private let stored = Mutex<[CreateNote.Input]>([])
        var all: [CreateNote.Input] { stored.withLock { $0 } }
        func append(_ input: CreateNote.Input) { stored.withLock { $0.append(input) } }
    }

    final class Flag: Sendable {
        private let stored: Mutex<Bool>
        init(_ value: Bool) { stored = Mutex(value) }
        var value: Bool {
            get { stored.withLock { $0 } }
            set { stored.withLock { $0 = newValue } }
        }
    }

    /// Registers a stand-in Notes on `router` that records each input and answers with `answer`.
    @discardableResult
    private func provide(on router: CapabilityRouter, _ answer: @escaping @Sendable (CreateNote.Input) async throws -> CreateNote.Output) async throws -> Inputs {
        let inputs = Inputs()
        let bus = RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("core.notes")))
        try await bus.register(CreateNote.self) { input in
            inputs.append(input)
            return try await answer(input)
        }
        return inputs
    }

    @Test(.timeLimit(.minutes(1))) func savesTheTypedNoteWithTheFixturesSourceAndShowsTheID() async throws {
        let router = CapabilityRouter()
        let inputs = try await provide(on: router) { _ in CreateNote.Output(noteID: "01ARZ3NDEKTSV4RRFFQ69G5FAV") }
        let model = try model(router: router)
        model.note = "Saved from Fixture"

        await model.saveToNotes()

        #expect(inputs.all == [CreateNote.Input(body: "Saved from Fixture", sourceURL: FixtureViewModel.saveToNotesSource)])
        #expect(model.savedNoteID == "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        #expect(model.problem == nil)
    }

    @Test(.timeLimit(.minutes(1))) func saysNotesIsntRunningWhenNothingProvidesCreateNote() async throws {
        let model = try model(router: CapabilityRouter())
        model.note = "Anything"

        await model.saveToNotes()

        #expect(model.savedNoteID == nil)
        #expect(model.problem == "Notes isn't running.")
    }

    @Test(.timeLimit(.minutes(1))) func saysNotesRefusedTheNoteForAContractFailure() async throws {
        let router = CapabilityRouter()
        _ = try await provide(on: router) { _ in throw CreateNote.Failure.bodyTooLong }
        let model = try model(router: router)
        model.note = "Too long, say"

        await model.saveToNotes()

        #expect(model.savedNoteID == nil)
        #expect(model.problem == "Notes refused the note.")
    }

    /// A storage failure isn't a refusal of the input (ISA-72 review): it reads like any failed save.
    @Test(.timeLimit(.minutes(1))) func aStorageFailureIsCouldNotSaveNotRefused() async throws {
        let router = CapabilityRouter()
        try await provide(on: router) { _ in throw CreateNote.Failure.storageFailed }
        let model = try model(router: router)
        model.note = "Anything"

        await model.saveToNotes()

        #expect(model.problem == "Could not save to Notes.")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [CreateNote.Failure.empty, .bodyTooLong, .unsupportedSourceURL, .sourceURLTooLong])
    func everyInputRefusalSaysRefused(_ failure: CreateNote.Failure) async throws {
        let router = CapabilityRouter()
        try await provide(on: router) { _ in throw failure }
        let model = try model(router: router)

        await model.saveToNotes()

        #expect(model.problem == "Notes refused the note.")
    }

    /// A second tap while a save runs does nothing, so a double tap can't make two notes; the button is disabled from
    /// `isSavingToNotes` meanwhile.
    @Test(.timeLimit(.minutes(1))) func aSecondTapWhileSavingMakesNoSecondNote() async throws {
        let router = CapabilityRouter()
        let gate = Gate()
        let inputs = try await provide(on: router) { _ in
            await gate.waitIgnoringCancellation()
            return CreateNote.Output(noteID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        }
        let model = try model(router: router)
        model.note = "Once"

        let first = Task { await model.saveToNotes() }
        await eventually { inputs.all.count == 1 && model.isSavingToNotes }
        await model.saveToNotes()
        gate.open()
        await first.value

        #expect(inputs.all.count == 1)
        #expect(!model.isSavingToNotes)
        #expect(model.savedNoteID == "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    }

    @Test(.timeLimit(.minutes(1))) func anyOtherErrorIsAPlainCouldNotSave() async throws {
        struct Unexpected: Error {}
        let router = CapabilityRouter()
        _ = try await provide(on: router) { _ in throw Unexpected() }
        let model = try model(router: router)

        await model.saveToNotes()

        #expect(model.problem == "Could not save to Notes.")
    }

    /// A save that works after a failed one clears the problem, and a failure after a save clears the old ID, so the
    /// screen never shows a result that isn't the last one.
    @Test(.timeLimit(.minutes(1))) func theScreenShowsOnlyTheLastResult() async throws {
        let router = CapabilityRouter()
        let fail = Flag(true)
        try await provide(on: router) { _ in
            if fail.value { throw CreateNote.Failure.empty }
            return CreateNote.Output(noteID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        }
        let model = try model(router: router)

        await model.saveToNotes()
        #expect(model.problem == "Notes refused the note.")
        fail.value = false
        await model.saveToNotes()
        #expect(model.problem == nil)
        #expect(model.savedNoteID == "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        fail.value = true
        await model.saveToNotes()
        #expect(model.savedNoteID == nil)
    }

    @Test func theSourceIsAWebAddressCreateNoteAccepts() throws {
        try CreateNote.Input(body: "", sourceURL: FixtureViewModel.saveToNotesSource).validate()
    }
}
