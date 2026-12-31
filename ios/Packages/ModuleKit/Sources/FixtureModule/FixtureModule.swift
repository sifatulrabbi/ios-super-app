import Foundation
import Observation
import Synchronization
import SwiftUI
import ModuleKit
import NotesContracts
import BrowserContracts

/// Development-only module that proves the hosting contract. It is not a product module and is left out of Release builds.
public final class FixtureModule: ShellModule {
    public static let descriptor = ModuleDescriptor(
        id: ModuleID("dev.fixture"),
        displayName: "Fixture",
        systemImage: "testtube.2",
        releaseVersion: "1.0.0",
        // 2 since ISA-46: the counter file became a record with a change time. `storageMigration` brings v1 data up.
        storageSchemaVersion: 2,
        enabledByDefault: true
    )

    /// The worked example of a real storage migration. Each step reads and writes frozen formats from `FixtureStorage`,
    /// never `FixtureCounter`'s live type. Validation really opens the counter the way `start()` does, so a step that
    /// wrote something unusable fails before the switch, and the shell keeps `data-v1` as it was. It can't tell "never
    /// saved" (no file, count 0) from a step that dropped the file, so that mistake would pass as an empty counter.
    public static let storageMigration = ModuleStorageMigration(
        oldestSupportedVersion: 1,
        migrate: { version, directory in
            switch version {
            case 1: try FixtureStorage.migrateV1ToV2(in: directory)
            default: throw FixtureError.noMigrationStep(from: version)
            }
        },
        validate: { directory in _ = try await FixtureCounter(file: directory.appendingPathComponent(FixtureStorage.fileName)).load() }
    )

    /// Lets tests drive the shell's startup paths through a real module.
    public final class StartScript: Sendable {
        public enum Behavior: String, Sendable {
            case succeed
            /// The first start throws; later starts succeed, so Retry recovers.
            case failOnce
            /// Never finishes on its own; ends only when cancelled.
            case hang
        }

        private let behavior: Behavior
        private let starts = Mutex(0)

        public init(_ behavior: Behavior) { self.behavior = behavior }

        fileprivate func run() async throws {
            let count = starts.withLock { $0 += 1; return $0 }
            switch behavior {
            case .succeed: return
            case .failOnce: if count == 1 { throw FixtureError.scriptedFailure }
            case .hang: try await Task.sleep(for: .seconds(86_400))
            }
        }
    }

    enum FixtureError: Error, Equatable {
        case scriptedFailure
        case unreadableCounter
        case noMigrationStep(from: Int)
        /// An Add after `stop()`.
        case counterClosed
    }

    private let context: ModuleContext
    private let script: StartScript
    let counter: FixtureCounter
    /// What this instance heard from the shell's lifecycle hooks, shown on its screen.
    let lifecycle = FixtureLifecycleCounts()
    /// The screen's state, held here rather than in the view so a PIN lock, which builds the screen again, keeps it.
    let screen: SessionScreenModel<FixtureViewModel>

    public init(context: ModuleContext, script: StartScript = StartScript(.succeed)) {
        self.context = context
        self.script = script
        let counter = FixtureCounter(file: context.storage.rootURL.appendingPathComponent(FixtureStorage.fileName))
        self.counter = counter
        screen = SessionScreenModel { _ in FixtureViewModel(counter: counter, context: context) }
    }

    public func start() async throws {
        try await script.run()
        // Reading the counter proves the private root is usable before the module reports ready.
        _ = try await counter.load()
        _ = try await context.settings.value(FixtureSettings.self)
        try await context.capabilities.register(FixtureEcho.self) { input in "Fixture heard: \(input)" }
        context.logger.info("Fixture started")
    }

    /// Waits for an Add in progress, then refuses new ones, so nothing writes the module's data after it stops.
    public func stop() async {
        await counter.close()
        await screen.drop()
        context.logger.info("Fixture stopped")
    }

    /// Hands the view the session's model rather than a new one. The destination comes from the session each time: it
    /// belongs to this opening of the screen, not to the model.
    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(FixtureView(model: screen.model(for: session), lifecycle: lifecycle, destination: session.destination))
    }
}

/// Counts each lifecycle event, so a UI test (or a person) can see the shell deliver them, the PIN lock included. Real
/// modules save state here and drop caches; see AUTHORING.md.
extension FixtureModule: ShellModuleLifecycle {
    public func appDidEnterBackground() async { await lifecycle.record(.background) }
    public func appWillEnterForeground() async { await lifecycle.record(.foreground) }
    public func didReceiveMemoryWarning() async { await lifecycle.record(.memoryWarning) }
}

/// One instance's lifecycle counts. They start at zero with each instance, so a restart or relaunch resets them.
@MainActor @Observable final class FixtureLifecycleCounts {
    enum Event { case background, foreground, memoryWarning }

    private(set) var backgrounds = 0
    private(set) var foregrounds = 0
    private(set) var memoryWarnings = 0

    nonisolated init() {}

    func record(_ event: Event) {
        switch event {
        case .background: backgrounds += 1
        case .foreground: foregrounds += 1
        case .memoryWarning: memoryWarnings += 1
        }
    }
}

/// The fixture's notifications point at "count"; anything else is stale and opens the root.
extension FixtureModule: ShellModuleRouting {
    public static let countDestination = "count"
    @MainActor public func accepts(destination: String) -> Bool { destination == Self.countDestination }
}

extension FixtureModule: ShellModuleSettingsUI {
    /// A fresh model each time is fine here, unlike `makeRootView`: its only state is the saved setting, saved on every
    /// change and read again on appear, so the screen the shell builds again after a lock shows the same setting.
    @MainActor public func makeSettingsView() -> AnyView {
        AnyView(FixtureSettingsView(model: FixtureSettingsModel(context: context)))
    }
}

/// The fixture's typed, shell-owned setting: how much "Add" adds.
public enum FixtureSettings: ModuleSettingsDefinition {
    public struct Value: Codable, Sendable, Equatable {
        public var step: Int
        public init(step: Int) { self.step = step }
    }
    public static let defaultValue = Value(step: 1)
    public static let schemaVersion = 1
}

/// The fixture's capability contract, kept here because only the fixture calls it. A contract other modules call goes in a
/// separate `<Name>Contracts` target, as Notes' CreateNote does (NotesContracts).
public enum FixtureEcho: ModuleAction {
    public typealias Input = String
    public typealias Output = String
    public static let id = CapabilityID("fixture.echo")
}

/// The fixture's on-disk formats, one frozen copy per storage version. Never edit a shipped version's type: a migration
/// step must keep producing exactly the format it was written for, whatever the live `FixtureCounter` becomes later.
enum FixtureStorage {
    static let fileName = "counter.json"

    /// Version 1: `{ "count": N }`.
    enum V1 {
        struct Counter: Codable { var count: Int }
    }

    /// Version 2: `{ "count": N, "updatedAt": <Unix ms of the last change> }`.
    enum V2 {
        struct Counter: Codable { var count: Int; var updatedAt: Int64 }
    }

    /// Rewrites a v1 counter as v2, in place, inside the shell's temporary copy. v1 kept no change time, so `updatedAt`
    /// is the v1 file's last modification, the closest record of when the count changed. A folder without the file (no
    /// Add yet) stays empty. An unreadable file throws and is left as it is; the shell's original is never touched anyway.
    static func migrateV1ToV2(in directory: URL) throws {
        let file = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        guard let old = try? JSONDecoder().decode(V1.Counter.self, from: Data(contentsOf: file)) else { throw FixtureModule.FixtureError.unreadableCounter }
        let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date ?? Date(timeIntervalSince1970: 0)
        let new = V2.Counter(count: old.count, updatedAt: Int64((modified.timeIntervalSince1970 * 1_000).rounded()))
        try JSONEncoder().encode(new).write(to: file, options: [.atomic, .completeFileProtection])
    }
}

/// The fixture's private data, as the running module reads and writes it: the count and when it last changed, in a JSON
/// file inside its storage root. Its shape matches `FixtureStorage.V2` today, but it is the live type and may move on.
///
/// An actor, which is the whole concurrency story: its methods run off the main actor, one at a time, so two quick
/// Adds can't both read the same count and lose one. The module and its screens share one instance per run.
actor FixtureCounter {
    private struct Stored: Codable { var count: Int; var updatedAt: Int64 }

    let file: URL
    private var closed = false

    init(file: URL) { self.file = file }

    /// 0 when nothing was saved yet. Anything that doesn't decode, including a v1 file that was never migrated, throws
    /// and is left as it is.
    func load() throws -> Int {
        guard FileManager.default.fileExists(atPath: file.path) else { return 0 }
        guard let stored = try? JSONDecoder().decode(Stored.self, from: Data(contentsOf: file)) else { throw FixtureModule.FixtureError.unreadableCounter }
        return stored.count
    }

    /// Adds `step` to the saved count and returns the new count. It reads the file rather than trusting the screen's
    /// copy, so an unreadable file throws and is never overwritten. Throws once the counter is closed.
    func add(_ step: Int) throws -> Int {
        guard !closed else { throw FixtureModule.FixtureError.counterClosed }
        let next = try load() + step
        let now = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        try JSONEncoder().encode(Stored(count: next, updatedAt: now)).write(to: file, options: [.atomic, .completeFileProtection])
        return next
    }

    /// Called from `stop()`. Runs after any Add already in progress, since the actor runs one call at a time, so once it
    /// returns nothing writes the file again for this run.
    func close() { closed = true }
}

@MainActor @Observable final class FixtureViewModel {
    private let counter: FixtureCounter
    private let context: ModuleContext
    /// nil until `load()` has read it.
    private(set) var count: Int?
    /// What ping, the badge, and notifications report: 0 until the count is read, as on a fresh install.
    private var shownCount: Int { count ?? 0 }
    private(set) var step = FixtureSettings.defaultValue.step
    private(set) var reply: String?
    private(set) var problem: String?
    /// Typed on the screen and never saved: it lives only in this model, so it shows whether the model survived a lock.
    var note = ""

    /// Touches no files; the screen calls `load()`.
    init(counter: FixtureCounter, context: ModuleContext) {
        self.counter = counter
        self.context = context
    }

    /// Reads the count (on the counter actor) and the settings at the same time.
    ///
    /// The count is taken only if nothing has set one yet: an Add that finished first set a newer count, and this read
    /// may be older. So `load()` doesn't refresh the count when the screen comes back; that's fine while this screen is
    /// the only thing that changes the file.
    func load() async {
        let counter = counter
        let settings = context.settings
        async let saved = counter.load()
        async let value = settings.value(FixtureSettings.self)
        do {
            let saved = try await saved
            if count == nil { count = saved }
        } catch {
            // A count already showing is still the last one saved; only a screen with no count reports the read.
            if count == nil { problem = "Could not read the count." }
        }
        do { step = try await value.step } catch { problem = "Could not read settings." }
    }

    /// Each Add's save is in order on the counter actor, so the file is always right. Two Adds that finish close together
    /// may come back to the main actor in either order, so the screen can show the older count for a moment, until the
    /// next Add or the next time the screen is built.
    func increment() async {
        do {
            let next = try await counter.add(step)
            count = next
            problem = nil
            context.shell.setActivityTitle("Count: \(next)")
        } catch {
            problem = "Could not save the count."
        }
    }

    func ping() async {
        do {
            reply = try await context.capabilities.perform(FixtureEcho.self, input: "ping \(shownCount)")
        } catch {
            problem = "Ping failed: \(error)"
        }
    }

    /// The source every "Save to Notes" sends, standing in for the page the Browser will send.
    static let saveToNotesSource = URL(string: "https://example.com/fixture")!

    /// The ID of the note the last "Save to Notes" made; nil before one, and after one that failed.
    private(set) var savedNoteID: String?

    /// Whether a "Save to Notes" is under way. The button is disabled meanwhile, and a call that comes anyway returns at
    /// once, so a double tap can't make two notes.
    private(set) var isSavingToNotes = false

    /// "Save to Notes": calls Notes' CreateNote through the shell with the typed note, the caller-side proof of the
    /// contract (Notes is the provider). The screen shows the new note's ID, or a short problem: Notes not running
    /// (`unavailable`), Notes refusing the input, or anything else, a storage failure in Notes included.
    func saveToNotes() async {
        guard !isSavingToNotes else { return }
        isSavingToNotes = true
        defer { isSavingToNotes = false }
        do {
            let output = try await context.capabilities.perform(CreateNote.self, input: CreateNote.Input(body: note, sourceURL: Self.saveToNotesSource))
            savedNoteID = output.noteID
            problem = nil
        } catch {
            savedNoteID = nil
            problem = switch error {
            case CapabilityError.unavailable: "Notes isn't running."
            case CreateNote.Failure.storageFailed: "Could not save to Notes."
            case is CreateNote.Failure: "Notes refused the note."
            default: "Could not save to Notes."
            }
        }
    }

    /// The ID of the tab the last "Open in Browser" made; nil before one, and after one that failed.
    private(set) var openedTabID: String?

    /// Whether an "Open in Browser" is under way. The button is disabled meanwhile, and a call that comes anyway returns
    /// at once, so a double tap can't open two tabs.
    private(set) var isOpeningInBrowser = false

    /// "Open in Browser" (ISA-57): calls the Browser's OpenURL through the shell with the address typed in the note field,
    /// the caller-side proof of the contract. The Browser opens a tab on it and shows itself; a call that works leaves this
    /// screen behind. An address the contract would refuse isn't sent. Otherwise this screen shows the tab's ID, or a
    /// short problem: the Browser not running (`unavailable`), a full tab list, or anything else.
    func openInBrowser() async {
        guard !isOpeningInBrowser else { return }
        let typed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: typed), (try? OpenURL.Input(url: url).validate()) != nil else {
            openedTabID = nil
            problem = "Type a web address (https://…) first."
            return
        }
        isOpeningInBrowser = true
        defer { isOpeningInBrowser = false }
        do {
            openedTabID = try await context.capabilities.perform(OpenURL.self, input: OpenURL.Input(url: url)).tabID
            problem = nil
        } catch {
            openedTabID = nil
            problem = switch error {
            case CapabilityError.unavailable: "The Browser isn't running."
            case OpenURL.Failure.tabLimitReached: "The Browser has too many tabs."
            default: "Could not open it in the Browser."
            }
        }
    }

    func showBadge() { context.shell.setBadge(shownCount) }
    func returnHome() { context.shell.returnHome() }

    /// Posts the current count into the account's Notification Center, and as an iOS alert too when `alert` is set and
    /// alerts were allowed.
    func notify(alert: Bool = false) async {
        do {
            try await context.notifications.post(ModuleNotification(title: "Fixture count", body: "The count is \(shownCount).", destination: FixtureModule.countDestination, alsoDeliverToSystem: alert))
            problem = nil
        } catch {
            problem = "Could not post a notification."
        }
    }

    private(set) var alertsStatus: PermissionStatus?

    /// Asks for iOS alerts in context: the user tapped a button that needs them.
    func allowAlerts() async {
        do {
            alertsStatus = try await context.permissions.request(.notifications)
            problem = nil
        } catch {
            problem = "Could not ask for alerts."
        }
    }
}

struct FixtureView: View {
    /// Owned by the module instance, so `@Bindable`, never `@State`: `@State` would keep the first model it was given
    /// for as long as this view lives, even after the module hands out another.
    @Bindable var model: FixtureViewModel
    var lifecycle: FixtureLifecycleCounts
    var destination: String?

    var body: some View {
        VStack(spacing: 18) {
            Text("Fixture module").font(.title.bold())
            if destination == FixtureModule.countDestination {
                Text("Opened from a notification").font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("fixtureOpenedFromNotification")
            }
            Text(model.count.map { "Count: \($0)" } ?? "Count: …")
                .font(.title2.monospacedDigit())
                .accessibilityIdentifier("fixtureCount")
            // Beside the field, not on a row of its own: the screen doesn't scroll and is nearly full.
            HStack {
                TextField("Note", text: $model.note)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("fixtureNote")
                Button("Save to Notes") { Task { await model.saveToNotes() } }
                    .disabled(model.isSavingToNotes)
                    .accessibilityIdentifier("fixtureSaveToNotes")
            }
            if let saved = model.savedNoteID {
                Text("Saved to Notes: \(saved)").font(.footnote.monospaced()).accessibilityIdentifier("fixtureSavedNote")
            }
            Button("Add \(model.step)") { Task { await model.increment() } }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("fixtureIncrement")
            // One row with "Open in Browser" (it opens what the note field holds), since the screen doesn't scroll.
            HStack {
                Button("Ping through the shell") { Task { await model.ping() } }
                    .accessibilityIdentifier("fixturePing")
                Button("Open in Browser") { Task { await model.openInBrowser() } }
                    .disabled(model.isOpeningInBrowser)
                    .accessibilityIdentifier("fixtureOpenInBrowser")
            }
            if let reply = model.reply {
                Text(reply).accessibilityIdentifier("fixtureReply")
            }
            Button("Show count as badge") { model.showBadge() }
                .accessibilityIdentifier("fixtureBadge")
            Button("Notify") { Task { await model.notify() } }
                .accessibilityIdentifier("fixtureNotify")
            HStack {
                Button("Allow alerts") { Task { await model.allowAlerts() } }
                    .accessibilityIdentifier("fixtureAllowAlerts")
                Button("Notify with alert") { Task { await model.notify(alert: true) } }
                    .accessibilityIdentifier("fixtureNotifyWithAlert")
            }
            if let status = model.alertsStatus {
                Text("Alerts: \(String(describing: status))").accessibilityIdentifier("fixtureAlertsStatus")
            }
            Button("Back to Home") { model.returnHome() }
                .accessibilityIdentifier("fixtureHome")
            if let problem = model.problem { Text(problem).foregroundStyle(.red) }
            HStack(spacing: 12) {
                Text("Background: \(lifecycle.backgrounds)").accessibilityIdentifier("fixtureBackgroundCount")
                Text("Foreground: \(lifecycle.foregrounds)").accessibilityIdentifier("fixtureForegroundCount")
                Text("Memory: \(lifecycle.memoryWarnings)").accessibilityIdentifier("fixtureMemoryWarningCount")
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.secondary)
            Text("Count is saved in this module's private storage. Change the step in Settings.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        // Keyed to the model, so a new session's model loads even if SwiftUI kept this view.
        .task(id: ObjectIdentifier(model)) { await model.load() }
    }
}

@MainActor @Observable final class FixtureSettingsModel {
    private let context: ModuleContext
    private(set) var step = FixtureSettings.defaultValue.step
    private(set) var problem: String?

    init(context: ModuleContext) { self.context = context }

    func load() async {
        do { step = try await context.settings.value(FixtureSettings.self).step } catch { problem = "Could not read settings." }
    }

    func setCountsByTen(_ on: Bool) async {
        let next = on ? 10 : 1
        do {
            try await context.settings.set(FixtureSettings.Value(step: next), for: FixtureSettings.self)
            step = next
            problem = nil
        } catch {
            problem = "Could not save settings."
        }
    }
}

/// Shown inside the shell's Settings screen.
struct FixtureSettingsView: View {
    @State var model: FixtureSettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("Count by 10", isOn: Binding(get: { model.step == 10 }, set: { on in Task { await model.setCountsByTen(on) } }))
                    .accessibilityIdentifier("fixtureCountByTen")
                if let problem = model.problem { Text(problem).foregroundStyle(.red) }
            } header: {
                ScreenTitle("Fixture")
            }
        }
        .task { await model.load() }
    }
}
