import Foundation
import SwiftUI
import Testing
import ModuleKit
@testable import ModuleHost
import NotesContracts
@testable import NotesModule

/// Notes' side of CreateNote (ISA-72): it registers in `start()`, writes the note, answers with its ID, refuses bad input,
/// turns "Notes isn't running" into `unavailable`, and shows the new note in an open list. The calls go through the
/// shell's real capability router, the way another module's would.
@MainActor struct NotesCreateNoteTests {
    private let input = CreateNote.Input(body: "Read later", sourceURL: URL(string: "https://example.com/a"))

    /// A started Notes on a real router, and a bus in another module's name to call it with.
    private struct Started {
        let module: NotesModule
        let router: CapabilityRouter
        let caller: RunCapabilityBus
    }

    /// Notes over `repository` (the SQLite one under `services` when nil), started.
    private func started(_ services: TestServices, repository: (any NotesRepository)? = nil) async throws -> Started {
        let router = CapabilityRouter()
        let context = services.context(capabilities: RunCapabilityBus(router: router, run: ModuleRun(moduleID: NotesModule.descriptor.id)))
        let module = repository.map { NotesModule(context: context, repository: $0) } ?? NotesModule(context: context)
        try await module.start()
        return Started(module: module, router: router, caller: RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("test.caller"))))
    }

    @Test(.timeLimit(.minutes(1))) func createNoteWritesTheNoteAndItsIDRoundTrips() async throws {
        // Held for the whole test: its folder (the SQLite file's) is removed when it goes.
        let services = try TestServices()
        let notes = try await started(services)

        let output = try await notes.caller.perform(CreateNote.self, input: input)

        #expect(ULID.isCanonical(output.noteID))
        let saved = try #require(try await notes.module.repository.note(id: output.noteID))
        #expect(saved.body == "Read later\n\nhttps://example.com/a")
        #expect(saved.title == "Read later")
        #expect(notes.module.accepts(destination: NoteDestination.make(noteID: output.noteID)), "The ID routes back to the note")
        await notes.module.stop()
    }

    /// Pages that aren't http keep their address in the note too (ISA-72 review), and credentials are removed first.
    @Test(.timeLimit(.minutes(1))) func theStoredNoteKeepsAnyAddressWithoutCredentials() async throws {
        let services = try TestServices()
        let notes = try await started(services)

        let file = try await notes.caller.perform(CreateNote.self, input: CreateNote.Input(body: "Local page", sourceURL: URL(string: "file:///Users/me/page.html")))
        let blank = try await notes.caller.perform(CreateNote.self, input: CreateNote.Input(body: "", sourceURL: URL(string: "about:blank")))
        let login = try await notes.caller.perform(CreateNote.self, input: CreateNote.Input(body: "Dashboard", sourceURL: URL(string: "https://me:hunter2@example.com/dash?tab=1")))

        #expect(try await notes.module.repository.note(id: file.noteID)?.body == "Local page\n\nfile:///Users/me/page.html")
        #expect(try await notes.module.repository.note(id: blank.noteID)?.body == "about:blank")
        let stored = try #require(try await notes.module.repository.note(id: login.noteID)?.body)
        #expect(stored == "Dashboard\n\nhttps://example.com/dash?tab=1")
        #expect(!stored.contains("hunter2") && !stored.contains("me:"))
        await notes.module.stop()
    }

    /// The URL goes on its own line after the body, or is the whole text when the body is blank, so the note's title is
    /// the body's first line and nothing about the schema changes.
    @Test func theNoteTextIsTheBodyThenTheSourceURL() {
        let url = URL(string: "https://example.com/page")
        #expect(NotesModule.noteText(for: CreateNote.Input(body: "Title\nmore")) == "Title\nmore")
        #expect(NotesModule.noteText(for: CreateNote.Input(body: "Title", sourceURL: url)) == "Title\n\nhttps://example.com/page")
        #expect(NotesModule.noteText(for: CreateNote.Input(body: "", sourceURL: url)) == "https://example.com/page")
        #expect(NotesModule.noteText(for: CreateNote.Input(body: " \n ", sourceURL: url)) == "https://example.com/page")
    }

    @Test(.timeLimit(.minutes(1))) func badInputIsRefusedAndNothingIsWritten() async throws {
        let services = try TestServices()
        let repository = InMemoryNotesRepository()
        let notes = try await started(services, repository: repository)
        let caller = notes.caller

        await #expect(throws: CreateNote.Failure.empty) { try await caller.perform(CreateNote.self, input: CreateNote.Input(body: "  \n")) }
        await #expect(throws: CreateNote.Failure.unsupportedSourceURL) {
            try await caller.perform(CreateNote.self, input: CreateNote.Input(body: "x", sourceURL: URL(string: "JavaScript:alert(1)")))
        }
        await #expect(throws: CreateNote.Failure.sourceURLTooLong) {
            let long = URL(string: "https://example.com/?q=" + String(repeating: "a", count: CreateNote.Input.maxSourceURLLength))
            return try await caller.perform(CreateNote.self, input: CreateNote.Input(body: "x", sourceURL: long))
        }
        await #expect(throws: CreateNote.Failure.bodyTooLong) {
            try await caller.perform(CreateNote.self, input: CreateNote.Input(body: String(repeating: "a", count: CreateNote.Input.maxBodyLength + 1)))
        }

        #expect(await repository.all.isEmpty)
        await notes.module.stop()
    }

    /// A storage error never reaches the caller as is: its description could hold note text or a path.
    @Test(.timeLimit(.minutes(1))) func aStorageErrorIsReportedWithoutItsContents() async throws {
        let repository = InMemoryNotesRepository()
        let notes = try await started(try TestServices(), repository: repository)
        await repository.setCreatesFail(true)

        await #expect(throws: CreateNote.Failure.storageFailed) { try await notes.caller.perform(CreateNote.self, input: input) }
        await notes.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func registeredInStartAndGoneOnceTheRunCloses() async throws {
        let services = try TestServices()
        let router = CapabilityRouter()
        let run = ModuleRun(moduleID: NotesModule.descriptor.id)
        let module = NotesModule(context: services.context(capabilities: RunCapabilityBus(router: router, run: run)), repository: InMemoryNotesRepository())
        let caller = RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("test.caller")))
        #expect(await router.registeredIDs().isEmpty, "Nothing before start()")

        try await module.start()
        #expect(await router.registeredIDs() == [CreateNote.id])
        _ = try await caller.perform(CreateNote.self, input: input)

        // What the module's lane does on a stop: close the run, then call stop().
        await router.close(run)
        await module.stop()
        #expect(await router.registeredIDs().isEmpty)
        await #expect(throws: CapabilityError.unavailable(CreateNote.id)) { try await caller.perform(CreateNote.self, input: input) }
    }

    @Test(.timeLimit(.minutes(1))) func aFailedStartRegistersNothing() async throws {
        let services = try TestServices()
        try Data(String(repeating: "not sqlite ", count: 200).utf8).write(to: services.folder.notesFile)
        let router = CapabilityRouter()
        let module = NotesModule(context: services.context(capabilities: RunCapabilityBus(router: router, run: ModuleRun(moduleID: NotesModule.descriptor.id))))

        await #expect(throws: (any Error).self) { try await module.start() }

        #expect(await router.registeredIDs().isEmpty)
        await module.stop()
    }

    /// The handler runs on the caller's task, so a caller that looked it up just before the run closed can still reach
    /// it after `stop()`. The closed repository's error comes back as `unavailable`, the same answer as no provider.
    @Test(.timeLimit(.minutes(1))) func aCallThatReachesAStoppedNotesIsUnavailable() async throws {
        let repository = InMemoryNotesRepository()
        let notes = try await started(try TestServices(), repository: repository)
        let handler = try await notes.router.handler(for: CreateNote.id)

        await notes.module.stop()

        await #expect(throws: CapabilityError.unavailable(CreateNote.id)) { _ = try await handler(input) }
        #expect(await repository.all.isEmpty)
    }

    /// The list open on screen holds the new note by the time the caller hears its ID.
    @Test(.timeLimit(.minutes(1))) func anOpenListShowsTheNewNote() async throws {
        let notes = try await started(try TestServices(), repository: InMemoryNotesRepository())
        let model = notes.module.screen.model(for: ModuleSession(id: "session-1"))
        await model.refresh()
        #expect(model.notes.isEmpty)

        let output = try await notes.caller.perform(CreateNote.self, input: input)

        #expect(model.notes.map(\.id) == [output.noteID])
        await notes.module.stop()
    }

    /// An open editor stays on its note, with its draft; only the list behind it gains the new note.
    @Test(.timeLimit(.minutes(1))) func anOpenEditorKeepsItsNoteWhileTheListGainsTheNewOne() async throws {
        let notes = try await started(try TestServices(), repository: InMemoryNotesRepository())
        let model = notes.module.screen.model(for: ModuleSession(id: "session-1"))
        await model.create()
        let editing = try #require(model.editingID)
        model.edit("Typing")

        let output = try await notes.caller.perform(CreateNote.self, input: input)

        #expect(model.editingID == editing)
        #expect(model.draft == "Typing")
        #expect(Set(model.notes.map(\.id)) == [editing, output.noteID])
        await notes.module.stop()
    }

    /// On a real host with another module calling: Notes answers while it runs, and once it is turned off the caller
    /// gets `unavailable`.
    @Test(.timeLimit(.minutes(1))) func aRealHostRoutesCreateNoteUntilNotesIsTurnedOff() async throws {
        let folder = try TemporaryFolder()
        let notes = NotesModule.descriptor.id
        let registry = try ModuleRegistry([
            ModuleEntry(descriptor: NotesModule.descriptor, storageMigration: NotesModule.storageMigration, cleanupExternalData: nil) { NotesModule(context: $0) },
            ModuleEntry(descriptor: CallerModule.descriptor) { CallerModule(context: $0) },
        ])
        let host = ModuleHost(registry: registry)
        await host.start(in: TestWorkspace(root: folder.url))
        #expect(await eventually { host.health(notes) == .ready && host.health(CallerModule.descriptor.id) == .ready })
        let caller = try #require(host.module(CallerModule.descriptor.id) as? CallerModule)

        let output = try await caller.bus.perform(CreateNote.self, input: input)
        #expect(ULID.isCanonical(output.noteID))

        // The stop runs in Notes' lane after this returns, so the registration is gone soon after, not at once.
        try await host.setEnabled(false, for: notes)
        let input = input
        #expect(await eventuallyAsync {
            do {
                _ = try await caller.bus.perform(CreateNote.self, input: input)
                return false
            } catch {
                return error as? CapabilityError == .unavailable(CreateNote.id)
            }
        })
        await host.stopAll()
    }

    /// The accepted trade-off in `CreateNote`'s comment: a note made just before Clear Data gets its ID back, and the
    /// clear then deletes it; following that ID says the note was deleted.
    @Test(.timeLimit(.minutes(1))) func aNoteMadeJustBeforeClearDataIsClearedWithTheRest() async throws {
        let folder = try TemporaryFolder()
        let notes = NotesModule.descriptor.id
        let host = ModuleHost(registry: try ModuleRegistry([
            ModuleEntry(descriptor: NotesModule.descriptor, storageMigration: NotesModule.storageMigration, cleanupExternalData: nil) { NotesModule(context: $0) },
            ModuleEntry(descriptor: CallerModule.descriptor) { CallerModule(context: $0) },
        ]))
        await host.start(in: TestWorkspace(root: folder.url))
        #expect(await eventually { host.health(notes) == .ready && host.health(CallerModule.descriptor.id) == .ready })
        let caller = try #require(host.module(CallerModule.descriptor.id) as? CallerModule)
        let output = try await caller.bus.perform(CreateNote.self, input: input)

        try await host.clearData(for: notes)

        #expect(await eventually { host.health(notes) == .ready })
        let restarted = try #require(host.module(notes) as? NotesModule)
        #expect(try await restarted.repository.note(id: output.noteID) == nil)
        let model = restarted.screen.model(for: ModuleSession(id: "session-1"))
        await model.follow(destination: NoteDestination.make(noteID: output.noteID))
        #expect(model.problem == "That note was deleted.")
        await host.stopAll()
    }
}

/// Provides nothing and keeps its bus, so a test can call Notes the way another module would.
final class CallerModule: ShellModule {
    static let descriptor = ModuleDescriptor(id: ModuleID("test.caller"), displayName: "Caller", systemImage: "phone", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
    let bus: any CapabilityBus
    init(context: ModuleContext) { bus = context.capabilities }
    func start() async throws {}
    func stop() async {}
    @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(EmptyView()) }
}
