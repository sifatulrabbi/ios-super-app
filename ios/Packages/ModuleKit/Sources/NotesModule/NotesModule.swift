import Foundation
import SwiftUI
import ModuleKit
import NotesContracts

/// Plain-text notes, kept in one SQLite file under the module's storage root. The first product module; it ships in
/// Release. See AUTHORING.md for the contract it follows.
public final class NotesModule: ShellModule {
    public static let descriptor = ModuleDescriptor(
        // Permanent: it names the module's storage folder and its rows in the shell database. Never change or reuse it.
        id: ModuleID("core.notes"),
        displayName: "Notes",
        systemImage: "note.text",
        releaseVersion: "1.0.0",
        // Equal to the notes file's `PRAGMA user_version` (`NotesSchema.version`). Bump both together, with a step below.
        // 2 since ISA-73: the `pinned` column.
        storageSchemaVersion: 2,
        enabledByDefault: true
    )

    /// The shell runs each step on its copy of the old folder. A step opens the copy's `notes.sqlite`, changes the schema
    /// with frozen SQL from `NotesSchema`, sets `user_version`, and closes it before returning. A version with no step
    /// throws, so a bump without a real step fails the start with the old data untouched. Validation really opens the
    /// copy, as `start()` does, and closes it.
    public static let storageMigration = ModuleStorageMigration(
        oldestSupportedVersion: 1,
        migrate: { version, directory in
            switch version {
            case 1: try NotesSchema.V1ToV2.run(in: directory)
            default: throw NotesRepositoryError.noMigrationStep(from: version)
            }
        },
        validate: { directory in try NotesSchema.validate(directory: directory) }
    )

    private let context: ModuleContext
    /// Internal so tests can prove it refuses writes once the module stopped.
    let repository: any NotesRepository
    /// The screen's state, in the instance so a PIN lock keeps the list, the open note, and its draft. A model let go
    /// (a new session replaced it, or `stop()`) first writes its draft, then closes, so nothing typed is lost and nothing
    /// is written after.
    let screen: SessionScreenModel<NotesScreenModel>

    /// Builds nothing heavy and touches no files: the host builds one instance per start attempt.
    public convenience init(context: ModuleContext) {
        self.init(context: context, repository: SQLiteNotesRepository(directory: context.storage.rootURL, logger: context.logger))
    }

    /// `repository` and `makeModel` are for tests. The model gets the shell to set the Recents title and full screen, and
    /// the settings to follow the sort order and preview.
    init(
        context: ModuleContext,
        repository: any NotesRepository,
        makeModel: (@MainActor @Sendable (any NotesRepository, ShellInteraction, ModuleSettings) -> NotesScreenModel)? = nil
    ) {
        self.context = context
        self.repository = repository
        let make = makeModel ?? { NotesScreenModel(repository: $0, shell: $1, settings: $2) }
        let shell = context.shell
        let settings = context.settings
        screen = SessionScreenModel(make: { _ in make(repository, shell, settings) }, willDrop: { model in
            await model.flush()
            model.close()
        })
    }

    /// Opens the notes file (creating it the first time) and checks its schema version, then reads the settings, so a file
    /// or settings this build can't read (a newer build's, say) fail here, on Home, with Retry and Clear Data, and are left
    /// as they were. Registers CreateNote last, so a start that fails never offers it; the host removes it again before
    /// `stop()`.
    public func start() async throws {
        try await repository.open()
        try Task.checkCancellation()
        _ = try await context.settings.value(NotesSettings.self)
        try Task.checkCancellation()
        let repository = repository
        let screen = screen
        try await context.capabilities.register(CreateNote.self) { input in
            try await Self.createNote(input, repository: repository, screen: screen)
        }
        context.logger.info("Notes started")
    }

    /// CreateNote's handler. It runs on the caller's task, so it can arrive just after `stop()` closed the repository;
    /// that comes back as `unavailable`, the same answer a caller gets when Notes isn't running. Any other storage error
    /// becomes `storageFailed`, since its description could hold note text or a path. The open list (if a screen was
    /// built) is read again before the caller hears the ID, so the note is already there.
    static func createNote(_ input: CreateNote.Input, repository: any NotesRepository, screen: SessionScreenModel<NotesScreenModel>) async throws -> CreateNote.Output {
        try input.validate()
        let note: Note
        do {
            note = try await repository.create(body: noteText(for: input))
        } catch let error as NotesRepositoryError where error == .closed || error == .notOpen {
            throw CapabilityError.unavailable(CreateNote.id)
        } catch {
            throw CreateNote.Failure.storageFailed
        }
        await screen.current?.refresh()
        return CreateNote.Output(noteID: note.id)
    }

    /// The text Notes keeps for a CreateNote: the body, then the source's stored address (credentials removed) on its own
    /// line after a blank one, or the address alone when the body is blank. The source has no column of its own.
    static func noteText(for input: CreateNote.Input) -> String {
        guard let source = input.storedSourceAddress else { return input.body }
        return input.hasText ? "\(input.body)\n\n\(source)" : source
    }

    /// Lets the screen's model go (its `willDrop` writes the draft and closes it, so nothing more is written), then closes
    /// the file. Safe without a start, after a failed one, and when repeated.
    public func stop() async {
        await screen.drop()
        await repository.close()
        context.logger.info("Notes stopped")
    }

    /// The destination comes from the session each time: it belongs to this opening of the screen, not to the model.
    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(NotesView(model: screen.model(for: session), destination: session.destination))
    }
}

/// `note:<ulid>` opens that note. Only the shape is checked here (this runs on the main actor and can't read the file);
/// a note that is gone is reported by the screen when it follows the destination.
extension NotesModule: ShellModuleRouting {
    @MainActor public func accepts(destination: String) -> Bool { NoteDestination.noteID(from: destination) != nil }
}

/// The destination format Notes routes: `note:` then the note's ULID.
enum NoteDestination {
    static let prefix = "note:"

    static func make(noteID: String) -> String { prefix + noteID }

    /// The canonical (uppercase) ID in `destination`, or nil when it isn't exactly `note:` and a ULID. The ID's case is
    /// normalized here, at the boundary, per the repo's ULID rule; the prefix and everything else must match as is. Only
    /// ASCII is folded: a non-ASCII letter whose uppercase is a ULID character (`ſ` becomes `S`) is refused.
    static func noteID(from destination: String) -> String? {
        guard destination.hasPrefix(prefix) else { return nil }
        let raw = destination.dropFirst(prefix.count)
        guard raw.allSatisfy(\.isASCII) else { return nil }
        let id = raw.uppercased()
        return ULID.isCanonical(id) ? id : nil
    }
}

extension NotesModule: ShellModuleLifecycle {
    /// iOS may end the app at any moment after this, so the draft is written now rather than when its wait ends.
    public func appDidEnterBackground() async {
        await Self.save(screen)
    }

    /// A session closed from Recents is let go now: its `willDrop` writes the draft and closes the model.
    public func sessionDidClose(_ sessionID: String) async {
        await screen.close(sessionID: sessionID)
    }

    @MainActor private static func save(_ screen: SessionScreenModel<NotesScreenModel>) async {
        await screen.current?.flush()
    }
}

/// Settings > Notes: the sort order and the preview line.
extension NotesModule: ShellModuleSettingsUI {
    /// A fresh model each time is fine here, unlike `makeRootView`: see `NotesSettingsModel`.
    @MainActor public func makeSettingsView() -> AnyView {
        AnyView(NotesSettingsView(model: NotesSettingsModel(settings: context.settings)))
    }
}
