import Foundation
import Observation
import SwiftUI
import ModuleKit

/// The smallest correct module, to copy when starting a new one. Read `AUTHORING.md` first. It is not registered in the
/// app; a copy is registered by adding one `ModuleEntry` to `AppModules.entries`.
///
/// To copy it: rename the target, the types, and the test target; pick a new, permanent `ModuleID`; keep the tests passing.
public final class TemplateModule: ShellModule {
    public static let descriptor = ModuleDescriptor(
        // Permanent: it names the module's storage folder and its rows in the shell database. Never change or reuse it.
        id: ModuleID("dev.template"),
        displayName: "Template",
        systemImage: "square.dashed",
        releaseVersion: "1.0.0",
        // Bump only when the files under the storage root change shape, and add the step to `storageMigration`.
        storageSchemaVersion: 1,
        enabledByDefault: false
    )

    /// How older private data reaches `descriptor.storageSchemaVersion`. At version 1 there is nothing older, so the host
    /// never calls `migrate` yet. It throws for every version, so a version bump without a real step fails the start
    /// (`storage_migration_failed`, old data untouched) instead of passing the data through unchanged. Each step writes
    /// the next version's format from frozen copies of both formats, never from today's `TemplateData`, which keeps changing.
    public static let storageMigration = ModuleStorageMigration(
        oldestSupportedVersion: 1,
        migrate: { version, _ in throw TemplateError.noMigrationStep(from: version) },
        // Must really open the data, so a step that wrote something unusable fails here, before the switch.
        validate: { directory in _ = try TemplateStore(directory: directory).load() }
    )

    private let context: ModuleContext
    private let store: TemplateStore
    /// The screen's state lives here, in the instance, not in the view: the shell builds the screen again after every PIN
    /// lock, and `@State` in it starts over each time. See "Screen state" in AUTHORING.md.
    let screen: SessionScreenModel<TemplateViewModel>

    /// Builds nothing heavy and touches no files: the host builds one instance per start attempt.
    public init(context: ModuleContext) {
        self.context = context
        store = TemplateStore(directory: context.storage.rootURL)
        screen = SessionScreenModel { _ in TemplateViewModel(context: context) }
    }

    /// Proves the module can use what it needs before it reports ready: its data opens and its settings read.
    public func start() async throws {
        _ = try store.load()
        _ = try await context.settings.value(TemplateSettings.self)
        context.logger.info("Template started")
    }

    /// Called once per instance, possibly after a start that threw, timed out, or was cancelled partway.
    public func stop() async {
        // Lets the screen's model go, so nothing it holds outlives this run.
        await screen.drop()
        context.logger.info("Template stopped")
    }

    /// Hands the view the session's model, made once and kept by `screen`; never a new model per call.
    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(TemplateView(model: screen.model(for: session)))
    }
}

/// Optional: the shell calls these on a running instance when the app leaves the screen, comes back, or is short of
/// memory, even while the PIN lock is up. Implement only the hooks you need; the others default to doing nothing. Each must
/// be quick (the shell cancels it after a few seconds), safe to repeat, and safe in any order.
extension TemplateModule: ShellModuleLifecycle {
    /// The template saves every change as it happens, so nothing is left to write. A module that buffers writes, or keeps
    /// a draft in memory, saves it here: iOS may end the app at any moment after this.
    public func appDidEnterBackground() async {
        context.logger.info("Template went to the background")
    }

    /// The template keeps no cache. A module with one (images, parsed pages, offscreen views' data) empties it here and
    /// rebuilds on demand.
    public func didReceiveMemoryWarning() async {
        context.logger.info("Template got a memory warning")
    }
}

/// The module's typed, shell-owned settings. The format version lives here and nowhere else.
///
/// To change `Value`'s encoded shape: bump `schemaVersion` by one and implement `migrate(from:payload:)` for the step from
/// the previous version. It must be pure and deterministic, because it may run more than once for the same saved row.
/// Each step decodes a frozen copy of the old shape and encodes a frozen copy of the next version's shape, not the current
/// `Value`: once a later version exists, the current `Value` is no longer what this step must produce.
public enum TemplateSettings: ModuleSettingsDefinition {
    public struct Value: Codable, Sendable, Equatable {
        public var greeting: String
        public init(greeting: String) { self.greeting = greeting }
    }
    public static let defaultValue = Value(greeting: "Hello")
    public static let schemaVersion = 1
}

enum TemplateError: Error, Equatable {
    case unreadableData
    case noMigrationStep(from: Int)
}

/// The module's private data: one JSON file under its storage root. Pick any format; the shell never reads it.
struct TemplateData: Codable, Equatable {
    var visits: Int
}

struct TemplateStore: Sendable {
    static let fileName = "template.json"
    let directory: URL

    private var file: URL { directory.appendingPathComponent(Self.fileName) }

    /// Empty data when nothing was saved yet. Unreadable data throws and is left as it is, for a later fix to recover.
    func load() throws -> TemplateData {
        guard FileManager.default.fileExists(atPath: file.path) else { return TemplateData(visits: 0) }
        guard let data = try? JSONDecoder().decode(TemplateData.self, from: Data(contentsOf: file)) else { throw TemplateError.unreadableData }
        return data
    }

    /// Atomic, with the same `.complete` protection the shell gives the module's folder.
    func save(_ data: TemplateData) throws {
        try JSONEncoder().encode(data).write(to: file, options: [.atomic, .completeFileProtection])
    }

    /// Counts one session and returns the saved data. `@concurrent`, so the file work never runs on the main actor even
    /// when the screen calls it.
    @concurrent func recordVisit() async throws -> TemplateData {
        var data = try load()
        data.visits += 1
        try save(data)
        return data
    }
}

/// The screen's state for one session. The module holds it (see `TemplateModule.screen`), so it outlives the screen's
/// views: a lock, or leaving for Home and coming back, finds the same model.
@MainActor @Observable final class TemplateViewModel {
    private let context: ModuleContext
    private let recordVisit: @Sendable () async throws -> TemplateData
    private(set) var greeting = TemplateSettings.defaultValue.greeting
    /// Sessions counted so far, saved in private storage (as `visits`).
    private(set) var visits = 0
    private(set) var problem: String?
    /// Whether this session was counted (or is being counted).
    private var counted = false

    /// `recordVisit` is for tests; the screen saves through the store.
    init(context: ModuleContext, recordVisit: (@Sendable () async throws -> TemplateData)? = nil) {
        self.context = context
        let store = TemplateStore(directory: context.storage.rootURL)
        self.recordVisit = recordVisit ?? { try await store.recordVisit() }
    }

    /// Runs each time the screen is built, which includes after every unlock, so it must be safe to repeat. The greeting is
    /// read again each time. The session counts once per model: this model serves one session for one run of the module,
    /// so a lock or a return from Home doesn't count, and a new session (after closing the old one in Recents) does. A
    /// restart or relaunch that restores the same session makes a new model, so it counts that session again.
    func load() async {
        do {
            greeting = try await context.settings.value(TemplateSettings.self).greeting
            if !counted {
                // Set before the await, so a second load that starts meanwhile doesn't count the same session.
                counted = true
                do {
                    // The file work runs off the main actor; only the result is assigned here.
                    visits = try await recordVisit().visits
                } catch {
                    counted = false
                    throw error
                }
            }
            problem = nil
        } catch {
            // Never show the error itself: it may hold module data.
            problem = "Could not load this module's data."
        }
    }
}

struct TemplateView: View {
    /// Owned by the module instance, so a plain property (or `@Bindable` when the view needs bindings), never `@State`.
    var model: TemplateViewModel

    var body: some View {
        VStack(spacing: 12) {
            Text(model.greeting).font(.title.bold())
            Text("Sessions: \(model.visits)").foregroundStyle(.secondary)
            if let problem = model.problem { Text(problem).foregroundStyle(.red) }
        }
        .padding(28)
        // Keyed to the model, so a new session's model loads even if SwiftUI kept this view.
        .task(id: ObjectIdentifier(model)) { await model.load() }
    }
}
