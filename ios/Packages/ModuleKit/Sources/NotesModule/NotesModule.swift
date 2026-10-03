import Foundation
import SwiftUI
import ModuleKit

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
        storageSchemaVersion: 1,
        enabledByDefault: true
    )

    /// At version 1 there is nothing older, so the host never calls `migrate` yet; it throws for every version, so a bump
    /// without a real step fails the start with the old data untouched. A step opens the copy's `notes.sqlite`, changes
    /// the schema, sets `user_version`, and closes it before returning. Validation really opens the copy and closes it.
    public static let storageMigration = ModuleStorageMigration(
        oldestSupportedVersion: 1,
        migrate: { version, _ in throw NotesRepositoryError.noMigrationStep(from: version) },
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

    /// `repository` and `makeModel` are for tests. The model gets the shell to set the Recents title and full screen.
    init(
        context: ModuleContext,
        repository: any NotesRepository,
        makeModel: (@MainActor @Sendable (any NotesRepository, ShellInteraction) -> NotesScreenModel)? = nil
    ) {
        self.context = context
        self.repository = repository
        let make = makeModel ?? { NotesScreenModel(repository: $0, shell: $1) }
        let shell = context.shell
        screen = SessionScreenModel(make: { _ in make(repository, shell) }, willDrop: { model in
            await model.flush()
            model.close()
        })
    }

    /// Opens the notes file (creating it the first time) and checks its schema version, so a file this build can't read
    /// fails here, on Home, with Retry and Clear Data, and is left as it was.
    public func start() async throws {
        try await repository.open()
        try Task.checkCancellation()
        context.logger.info("Notes started")
    }

    /// Lets the screen's model go (its `willDrop` writes the draft and closes it, so nothing more is written), then closes
    /// the file. Safe without a start, after a failed one, and when repeated.
    public func stop() async {
        await screen.drop()
        await repository.close()
        context.logger.info("Notes stopped")
    }

    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(NotesView(model: screen.model(for: session)))
    }
}

extension NotesModule: ShellModuleLifecycle {
    /// iOS may end the app at any moment after this, so the draft is written now rather than when its wait ends.
    public func appDidEnterBackground() async {
        await Self.save(screen)
    }

    @MainActor private static func save(_ screen: SessionScreenModel<NotesScreenModel>) async {
        await screen.current?.flush()
    }
}
