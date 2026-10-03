import Foundation
import Synchronization
import Testing
import ModuleKit
@testable import NotesModule

/// ISA-71: Notes' settings (sort order and a one-line preview), the Settings > Notes screen that writes them, and the
/// list that follows them.
@MainActor struct NotesSettingsTests {
    private func opened(_ notes: [Note] = []) async throws -> InMemoryNotesRepository {
        let repository = InMemoryNotesRepository(notes: notes)
        try await repository.open()
        return repository
    }

    private static func note(_ id: String, _ body: String, updated: Int64) -> Note {
        Note(id: id, body: body, createdAtMilliseconds: updated, updatedAtMilliseconds: updated)
    }

    /// The v1 row exactly as this build saves it: sorted keys, the sort as its raw name. Frozen: a later build must still
    /// read these bytes (through a migration step once the version moves on), so this string never changes.
    private static let v1Bytes = #"{"showPreview":false,"sortOrder":"title"}"#

    // MARK: The definition

    @Test func defaultsAreLastChangedFirstWithPreviews() {
        #expect(NotesSettings.schemaVersion == 1)
        #expect(NotesSettings.defaultValue == NotesSettings.Value(sortOrder: .updated, showPreview: true))
    }

    @Test(.timeLimit(.minutes(1))) func nothingSavedReadsAsTheDefaults() async throws {
        let settings = ModuleSettings(storage: MemorySettingsStorage())
        #expect(try await settings.value(NotesSettings.self) == NotesSettings.defaultValue)
    }

    /// Pins the encoded shape of version 1. A change to `Value` that changes these bytes needs a version bump and a step.
    @Test(.timeLimit(.minutes(1))) func aValueIsSavedAsTheFrozenV1Shape() async throws {
        let storage = MemorySettingsStorage()
        let settings = ModuleSettings(storage: storage)

        try await settings.set(NotesSettings.Value(sortOrder: .title, showPreview: false), for: NotesSettings.self)

        #expect(storage.current == StoredModuleSettings(schemaVersion: 1, payload: Data(Self.v1Bytes.utf8)))
    }

    @Test(.timeLimit(.minutes(1))) func frozenV1BytesReadBack() async throws {
        let settings = ModuleSettings(storage: MemorySettingsStorage(StoredModuleSettings(schemaVersion: 1, payload: Data(Self.v1Bytes.utf8))))
        #expect(try await settings.value(NotesSettings.self) == NotesSettings.Value(sortOrder: .title, showPreview: false))
    }

    /// Version 1 has nothing older, so Notes keeps the protocol's default step, which throws for every version; the shell
    /// then leaves the row untouched.
    @Test func everyMigrationStepThrowsAtVersionOne() {
        for version in [0, 1, 2, 7] {
            #expect(throws: ModuleSettingsError.migrationFailed(from: version, to: version + 1)) {
                try NotesSettings.migrate(from: version, payload: Data(Self.v1Bytes.utf8))
            }
        }
    }

    /// A newer build's row is refused for reads and writes alike, so neither screen can overwrite it.
    @Test(.timeLimit(.minutes(1))) func settingsFromANewerBuildAreRefusedAndLeftAlone() async throws {
        let storage = MemorySettingsStorage(newerBuildNotesSettings)
        let settings = ModuleSettings(storage: storage)
        let refused = ModuleSettingsError.schemaMismatch(stored: newerBuildNotesSettings.schemaVersion, expected: NotesSettings.schemaVersion)

        await #expect(throws: refused) { try await settings.value(NotesSettings.self) }
        await #expect(throws: refused) { try await settings.set(NotesSettings.defaultValue, for: NotesSettings.self) }
        await #expect(throws: refused) { try await settings.update(NotesSettings.self) { $0.showPreview = false } }

        #expect(storage.current == newerBuildNotesSettings)
    }

    // MARK: The list follows the settings

    @Test(.timeLimit(.minutes(1))) func theListStartsFromTheSavedSettings() async throws {
        let repository = try await opened([Self.note("01A", "Zebra", updated: 2), Self.note("01B", "apple", updated: 1)])
        let settings = ModuleSettings.inMemory
        try await settings.set(NotesSettings.Value(sortOrder: .title, showPreview: false), for: NotesSettings.self)
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: settings)
        let following = Task { await model.followSettings() }

        #expect(await eventually { model.sort == .title && !model.showPreview })
        await model.refresh()
        #expect(model.notes.map(\.title) == ["apple", "Zebra"])
        following.cancel()
        await following.value
    }

    /// A change saved elsewhere (Settings > Notes) reaches the open list while it follows the settings.
    @Test(.timeLimit(.minutes(1))) func aChangeFromTheSettingsScreenReachesTheList() async throws {
        let repository = try await opened([Self.note("01A", "Zebra", updated: 2), Self.note("01B", "apple", updated: 1)])
        let settings = ModuleSettings.inMemory
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: settings)
        let following = Task { await model.followSettings() }
        #expect(await eventually { model.settingsFollowers == 1 })
        await model.refresh()
        #expect(model.notes.map(\.id) == ["01A", "01B"], "Last changed first by default")
        #expect(model.showPreview)

        let screen = NotesSettingsModel(settings: settings)
        await screen.load()
        await screen.setSortOrder(.title)
        await screen.setShowPreview(false)

        #expect(await eventually { model.sort == .title && !model.showPreview })
        await model.refresh()
        #expect(model.notes.map(\.title) == ["apple", "Zebra"])
        following.cancel()
        await following.value
    }

    /// The list's own sort control writes the setting (there is one sort order, not a default plus a per-screen copy), and
    /// keeps the preview choice as saved.
    @Test(.timeLimit(.minutes(1))) func theListsSortControlSavesTheSetting() async throws {
        let settings = ModuleSettings.inMemory
        try await settings.set(NotesSettings.Value(sortOrder: .updated, showPreview: false), for: NotesSettings.self)
        let model = NotesScreenModel(repository: try await opened(), shell: .ignored, settings: settings)

        await model.chooseSort(.title)

        #expect(model.sort == .title)
        #expect(try await settings.value(NotesSettings.self) == NotesSettings.Value(sortOrder: .title, showPreview: false))
        #expect(model.problem == nil)
    }

    /// A sort that can't be saved goes back to the order that is saved, read again, not to what the list showed before:
    /// here the list wasn't following yet and showed the default, while the row says title.
    @Test(.timeLimit(.minutes(1))) func aSortThatCantBeSavedGoesBackToTheSavedOrderAndSaysSo() async throws {
        let storage = ControlledSettingsStorage()
        let settings = ModuleSettings(storage: storage)
        try await settings.set(NotesSettings.Value(sortOrder: .title, showPreview: true), for: NotesSettings.self)
        let model = NotesScreenModel(repository: try await opened(), shell: .ignored, settings: settings)
        #expect(model.sort == .updated, "Not following yet, so the default shows")
        storage.failNextSave()

        await model.chooseSort(.title)

        #expect(model.sort == .title, "What is saved, not the order shown before")
        #expect(model.problem == "Could not save the sort order.")
    }

    /// When the saved order can't be read either (the row is a newer build's), the list keeps the order it showed.
    @Test(.timeLimit(.minutes(1))) func aSortThatCantBeSavedOrReadKeepsTheOrderShownBefore() async throws {
        let model = NotesScreenModel(repository: try await opened(), shell: .ignored, settings: .fromANewerBuild)

        await model.chooseSort(.title)

        #expect(model.sort == .updated)
        #expect(model.problem == "Could not save the sort order.")
    }

    /// A newer choice made while a failing save was under way is kept: the failed save doesn't put back an order over it,
    /// and the newer choice's own save works and clears the problem.
    @Test(.timeLimit(.minutes(1))) func aNewerChoiceDuringAFailingSaveIsKept() async throws {
        let storage = ControlledSettingsStorage()
        let settings = ModuleSettings(storage: storage)
        let model = NotesScreenModel(repository: try await opened(), shell: .ignored, settings: settings)
        let saving = Mutex(false)
        storage.failNextSave()
        storage.hold(.save) { saving.withLock { $0 = true } }

        let first = Task { await model.chooseSort(.title) }
        #expect(await eventually { saving.withLock { $0 } }, "The title save is held mid-write")
        let newer = Task { await model.chooseSort(.updated) }
        #expect(await eventually { model.sort == .updated }, "The newer choice shows at once")
        storage.release(.save)
        await first.value
        #expect(model.sort == .updated, "The failed title save didn't replace the newer choice")
        await newer.value

        #expect(model.sort == .updated)
        #expect(try await settings.value(NotesSettings.self).sortOrder == .updated)
        #expect(model.problem == nil, "The newer save worked")
    }

    @Test(.timeLimit(.minutes(1))) func settingsThatCantBeReadKeepTheDefaultsAndSaySo() async throws {
        let model = NotesScreenModel(repository: try await opened(), shell: .ignored, settings: .fromANewerBuild)

        await model.followSettings()

        #expect(model.sort == .updated)
        #expect(model.showPreview)
        #expect(model.problem == NotesSettings.unreadableMessage)
    }

    /// A rebuilt screen (a lock, a return from Home) starts a new follower before SwiftUI cancels the old one. Ending the
    /// old one must not leave the model deaf: saves still reach it through the new one.
    @Test(.timeLimit(.minutes(1))) func anOverlappingFollowerKeepsTheListFollowingWhenTheOldOneEnds() async throws {
        let settings = ModuleSettings.inMemory
        let model = NotesScreenModel(repository: try await opened(), shell: .ignored, settings: settings)
        let old = Task { await model.followSettings() }
        #expect(await eventually { model.settingsFollowers == 1 })
        let rebuilt = Task { await model.followSettings() }
        #expect(await eventually { model.settingsFollowers == 2 }, "Both screens' followers listen for a moment")

        old.cancel()
        await old.value
        #expect(model.settingsFollowers == 1, "The rebuilt screen's follower still listens")
        try await settings.set(NotesSettings.Value(sortOrder: .title, showPreview: false), for: NotesSettings.self)

        #expect(await eventually { model.sort == .title && !model.showPreview })
        rebuilt.cancel()
        await rebuilt.value
        #expect(model.settingsFollowers == 0)
    }

    /// A save that lands while the follower's first read is still under way is not missed: it listens before it reads,
    /// and `ModuleSettings` runs the save after the read, so the save's notice reaches it.
    @Test(.timeLimit(.minutes(1))) func aSaveDuringTheFirstReadIsNotMissed() async throws {
        let storage = ControlledSettingsStorage()
        let settings = ModuleSettings(storage: storage)
        let model = NotesScreenModel(repository: try await opened(), shell: .ignored, settings: settings)
        let reading = Mutex(false)
        storage.hold(.load) { reading.withLock { $0 = true } }
        let following = Task { await model.followSettings() }
        #expect(await eventually { reading.withLock { $0 } }, "The first read is held")

        let saving = Task { try await settings.set(NotesSettings.Value(sortOrder: .title, showPreview: false), for: NotesSettings.self) }
        storage.release(.load)
        try await saving.value

        #expect(await eventually { model.sort == .title && !model.showPreview })
        following.cancel()
        await following.value
    }

    /// After a lock the screen is built again and a new follower runs on the same model. A value saved while no follower
    /// ran (the list was behind the PIN gate) shows on the rebuilt list.
    @Test(.timeLimit(.minutes(1))) func aListRebuiltAfterALockShowsWhatWasSavedWhileItWasAway() async throws {
        let repository = try await opened([Self.note("01A", "Zebra", updated: 2), Self.note("01B", "apple", updated: 1)])
        let settings = ModuleSettings.inMemory
        let model = NotesScreenModel(repository: repository, shell: .ignored, settings: settings)
        let beforeLock = Task { await model.followSettings() }
        #expect(await eventually { model.settingsFollowers == 1 })
        beforeLock.cancel()
        await beforeLock.value
        #expect(model.settingsFollowers == 0, "Locked: nothing follows")

        try await settings.set(NotesSettings.Value(sortOrder: .title, showPreview: false), for: NotesSettings.self)
        #expect(model.sort == .updated, "Nothing heard while away")
        let afterUnlock = Task { await model.followSettings() }

        #expect(await eventually { model.sort == .title && !model.showPreview })
        await model.refresh()
        #expect(model.notes.map(\.title) == ["apple", "Zebra"])
        afterUnlock.cancel()
        await afterUnlock.value
    }

    // MARK: The row's preview

    @Test(.timeLimit(.minutes(1))) func rowsShowAPreviewOnlyWhenTheSettingIsOn() async throws {
        let note = Self.note("01A", "Groceries\nmilk and eggs", updated: 1)
        let settings = ModuleSettings.inMemory
        let model = NotesScreenModel(repository: try await opened([note]), shell: .ignored, settings: settings)
        let following = Task { await model.followSettings() }
        #expect(await eventually { model.settingsFollowers == 1 })
        #expect(model.previewText(for: note) == "milk and eggs", "On by default")
        #expect(model.previewText(for: Self.note("01B", "Only a title", updated: 1)) == nil, "Nothing after the title, no line")

        try await settings.update(NotesSettings.self) { $0.showPreview = false }

        #expect(await eventually { model.previewText(for: note) == nil })
        following.cancel()
        await following.value
    }

    /// After `close()` (a stop, or a new session) the model ignores settings, like everything else.
    @Test(.timeLimit(.minutes(1))) func aClosedModelIgnoresSettings() async throws {
        let settings = ModuleSettings.inMemory
        let model = NotesScreenModel(repository: try await opened(), shell: .ignored, settings: settings)
        model.close()

        await model.followSettings()
        await model.chooseSort(.title)

        #expect(model.sort == .updated)
        #expect(try await settings.value(NotesSettings.self) == NotesSettings.defaultValue, "Nothing was saved")
    }

    // MARK: The settings screen

    @Test(.timeLimit(.minutes(1))) func theSettingsScreenShowsTheSavedValues() async throws {
        let settings = ModuleSettings.inMemory
        try await settings.set(NotesSettings.Value(sortOrder: .title, showPreview: false), for: NotesSettings.self)
        let screen = NotesSettingsModel(settings: settings)
        #expect(screen.value == NotesSettings.defaultValue, "Nothing is read until it loads")

        await screen.load()

        #expect(screen.value == NotesSettings.Value(sortOrder: .title, showPreview: false))
        #expect(screen.problem == nil)
    }

    /// Each control writes its own field and keeps the other as saved.
    @Test(.timeLimit(.minutes(1))) func theSettingsScreenWritesEachValue() async throws {
        let settings = ModuleSettings.inMemory
        let screen = NotesSettingsModel(settings: settings)
        await screen.load()

        await screen.setShowPreview(false)
        #expect(try await settings.value(NotesSettings.self) == NotesSettings.Value(sortOrder: .updated, showPreview: false))

        await screen.setSortOrder(.title)
        #expect(try await settings.value(NotesSettings.self) == NotesSettings.Value(sortOrder: .title, showPreview: false))
        #expect(screen.value == NotesSettings.Value(sortOrder: .title, showPreview: false))
        #expect(screen.problem == nil)
    }

    /// A field the list changed after this screen loaded is kept: each write starts from what is saved, not this
    /// screen's copy.
    @Test(.timeLimit(.minutes(1))) func aWriteKeepsWhatAnotherScreenSavedMeanwhile() async throws {
        let settings = ModuleSettings.inMemory
        let screen = NotesSettingsModel(settings: settings)
        await screen.load()
        let list = NotesScreenModel(repository: try await opened(), shell: .ignored, settings: settings)
        await list.chooseSort(.title)

        await screen.setShowPreview(false)

        #expect(try await settings.value(NotesSettings.self) == NotesSettings.Value(sortOrder: .title, showPreview: false))
    }

    /// ISA-71 review: each control starts its own task, so a quick Title then preview switch ran two read-change-saves at
    /// once and the second could save over the first. Here the first is held mid-save while the second starts.
    @Test(.timeLimit(.minutes(1))) func twoQuickChangesOnTheSettingsScreenAreBothSaved() async throws {
        let storage = ControlledSettingsStorage()
        let settings = ModuleSettings(storage: storage)
        let screen = NotesSettingsModel(settings: settings)
        await screen.load()
        let saving = Mutex(false)
        storage.hold(.save) { saving.withLock { $0 = true } }

        let sort = Task { await screen.setSortOrder(.title) }
        #expect(await eventually { saving.withLock { $0 } }, "The sort's save is held")
        let preview = Task { await screen.setShowPreview(false) }
        storage.release(.save)
        await sort.value
        await preview.value

        #expect(try await settings.value(NotesSettings.self) == NotesSettings.Value(sortOrder: .title, showPreview: false))
        #expect(screen.value == NotesSettings.Value(sortOrder: .title, showPreview: false))
    }

    /// Both pickers show these words for each order.
    @Test func eachSortOrderHasItsLabel() {
        #expect(NoteSort.updated.label == "Last changed")
        #expect(NoteSort.title.label == "Title")
    }

    @Test(.timeLimit(.minutes(1))) func theSettingsScreenSaysWhenItCantReadOrSave() async throws {
        let screen = NotesSettingsModel(settings: .fromANewerBuild)

        await screen.load()
        #expect(screen.problem == NotesSettings.unreadableMessage)

        await screen.setShowPreview(false)
        #expect(screen.problem == "Could not save Notes settings.")
        #expect(screen.value == NotesSettings.defaultValue, "The screen keeps showing what is saved")
    }

    // MARK: The preview line

    @Test func thePreviewIsTheTextAfterTheTitleOnOneLine() {
        #expect(Note.preview(of: "Groceries\nmilk\n\n  eggs  ") == "milk eggs")
        #expect(Note.preview(of: "\n  \nTitle line\n\tsecond\tline\n") == "second line")
        #expect(Note.preview(of: "Only a title") == "")
        #expect(Note.preview(of: "Title\n \n\t\n") == "")
        #expect(Note.preview(of: "") == "")
        #expect(Note.preview(of: "   \n  ") == "")
    }

    /// The row asks on every build, so a long note is cut early rather than read to the end.
    @Test func aLongPreviewIsCut() {
        let body = "Title\n" + String(repeating: "word ", count: 10_000)
        let preview = Note.preview(of: body)
        #expect(preview.count <= Note.maxPreviewLength)
        #expect(preview.hasPrefix("word word"))
    }
}
