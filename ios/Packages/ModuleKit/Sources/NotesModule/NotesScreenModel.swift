import Foundation
import Observation
import ModuleKit

/// The Notes screen's state for one session: the list, the search and sort, which note is open, and its draft. The module
/// holds it (see `NotesModule.screen`), so a PIN lock, which builds the screen again, finds the draft still there.
///
/// Saving: every edit restarts a short wait (`debounce`); when it ends, the draft is written. `flush()` writes at once; the
/// module calls it when the app goes to the background and when it stops. Writes run one after another, oldest first, so
/// an older draft never lands on top of a newer one. After `close()` nothing is written.
///
/// The shell: while a note is open, the session's Recents title is "Editing: <its first line>"; at the list it is cleared.
/// Full screen is the shell's, read through `shell.isFullScreen`, never copied here; leaving the editor turns it off.
/// After `close()` the model never calls the shell again, since its session may have been replaced.
///
/// Settings (ISA-71): the sort order and the preview line come from `NotesSettings`. `followSettings()` reads them and
/// then applies every later save, from Settings > Notes or from this list's own sort control (`chooseSort`), which saves
/// the setting rather than keeping a copy of its own: there is one sort order.
@MainActor @Observable final class NotesScreenModel {
    private let repository: any NotesRepository
    private let shell: ShellInteraction
    private let settings: ModuleSettings
    private let debounce: Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    /// The list as shown: matching `query`, in `sort` order.
    private(set) var notes: [Note] = []
    /// What the search field holds. `refresh()` applies it.
    var query = ""
    /// The saved sort order (`NotesSettings.sortOrder`); change it through `chooseSort(_:)`. `refresh()` applies it.
    private(set) var sort = NotesSettings.defaultValue.sortOrder
    /// Whether rows show a line of the note's text (`NotesSettings.showPreview`).
    private(set) var showPreview = NotesSettings.defaultValue.showPreview
    /// How many `followSettings()` calls are listening for saves now (a rebuilt screen may start one before the old one's
    /// cancellation ends it). Only tests read it, to know when a save will be heard.
    private(set) var settingsFollowers = 0
    /// The note open in the editor, or nil for the list. Kept here, not in a pushed screen, so a lock comes back to it.
    private(set) var editingID: String? {
        didSet {
            guard editingID != oldValue else { return }
            // Another note, or none: the last save's failure belonged to the note that was open.
            saveFailed = false
            refreshShellPresence(leftEditor: editingID == nil)
        }
    }
    /// The open note's text as typed. Change it through `edit(_:)`, which schedules the save.
    private(set) var draft = "" {
        didSet { if draft != oldValue { refreshShellPresence() } }
    }
    /// Why the list couldn't be read; cleared by the next read that works.
    private(set) var listProblem: String?
    /// Why a save, create, open, or delete failed; cleared only by the next one that works, never by a list read, so a
    /// failed save stays on screen (a lock's rebuild refreshes the list) while its draft is still unsaved.
    private(set) var actionProblem: String?
    /// What the screen shows: short and data-free, the action's problem first.
    var problem: String? { actionProblem ?? listProblem }

    /// The open note's body as last saved, to tell whether `draft` still needs writing.
    private var savedBody = ""
    /// Whether the open note's last save attempt failed. Cleared by a save that works and by leaving or switching the note.
    private var saveFailed = false
    private var pendingSave: Task<Void, Never>?
    private var lastWrite: Task<Void, Never>?
    /// Set by `close()`; readable so a test can wait for a `willDrop` to finish rather than for its write alone.
    private(set) var closed = false

    /// Touches no files, reads no settings, and doesn't call the shell. `shell` and `settings` are the module's
    /// (`context.shell`, `context.settings`); there are no defaults, so a model can't be built that silently tells the
    /// shell nothing or ignores the saved settings. `sleep` is for tests, which hold the debounce open.
    init(
        repository: any NotesRepository,
        shell: ShellInteraction,
        settings: ModuleSettings,
        debounce: Duration = .milliseconds(800),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.repository = repository
        self.shell = shell
        self.settings = settings
        self.debounce = debounce
        self.sleep = sleep
    }

    /// Whether the open note has edits not yet written.
    var hasUnsavedChanges: Bool { editingID != nil && draft != savedBody }

    // MARK: Shell

    /// The longest Recents title Notes sets, ellipsis included. The shell has no limit of its own and Recents shows the
    /// title on one row, so a pasted paragraph as the first line is cut here.
    static let maxActivityTitleLength = 60

    /// "Editing: " and the note's title (its first line with text, trimmed), cut to `maxActivityTitleLength`.
    static func activityTitle(editing body: String) -> String {
        let full = "Editing: \(Note.title(of: body))"
        guard full.count > maxActivityTitleLength else { return full }
        let kept = full.prefix(maxActivityTitleLength - 1)
        return String(kept.reversed().drop(while: \.isWhitespace).reversed()) + "…"
    }

    /// Whether the shell is in full screen for this screen now. Read from the shell every time: the shell leaves full
    /// screen on its own (its handle, the screen closing), and this model outlives the screen.
    var isFullScreen: Bool { shell.isFullScreen }

    func toggleFullScreen() {
        guard !closed else { return }
        shell.requestFullScreen(!shell.isFullScreen)
    }

    /// The one place the model tells the shell about itself: the Recents title for the open note (nothing at the list),
    /// and, on leaving the editor, the end of full screen. Runs whenever the open note or its text changes (their
    /// `didSet`), and from `refresh()`. The shell ignores a title equal to the one it has, so it is cheap on every
    /// keystroke. Never after `close()`: the session may belong to another model by then.
    private func refreshShellPresence(leftEditor: Bool = false) {
        guard !closed else { return }
        if leftEditor { shell.requestFullScreen(false) }
        shell.setActivityTitle(editingID == nil ? nil : Self.activityTitle(editing: draft))
    }

    // MARK: Settings

    /// Applies the saved settings, then every later save, until the calling task is cancelled. The screen runs it in a
    /// task tied to the model, so it starts again (and reads again) each time the screen is built, after every unlock
    /// and on every return from Settings. Several may run for a moment while a rebuilt screen replaces the old one; each
    /// applies the same saves, so that is harmless. Listens before it reads, so a save that lands during the read is
    /// heard afterwards (`ModuleSettings` runs it after the read). Settings that can't be read leave the defaults
    /// showing, with a problem, and it returns.
    func followSettings() async {
        guard !closed else { return }
        let changes = settings.changes(NotesSettings.self)
        settingsFollowers += 1
        defer { settingsFollowers -= 1 }
        do {
            apply(try await settings.value(NotesSettings.self))
        } catch {
            // The start reads the settings too, so this is rare: a row changed since then.
            if !closed { actionProblem = NotesSettings.unreadableMessage }
            return
        }
        for await value in changes {
            guard !closed else { return }
            apply(value)
        }
    }

    private func apply(_ value: NotesSettings.Value) {
        guard !closed else { return }
        sort = value.sortOrder
        showPreview = value.showPreview
    }

    /// The line under a row's title: the note's preview when the setting is on and there is text after the title,
    /// otherwise nil, so the row has no empty line.
    func previewText(for note: Note) -> String? {
        guard showPreview else { return nil }
        let preview = note.preview
        return preview.isEmpty ? nil : preview
    }

    /// What the list's sort control calls. Shows the new order at once and saves it as the setting. A save that fails
    /// says so and goes back to the order that is saved, read again, so the list never shows an order the settings don't
    /// hold; if that can't be read either, the order shown before stays. A newer choice made meanwhile (another pick, or
    /// a save from Settings) is left alone: its own save decides.
    func chooseSort(_ choice: NoteSort) async {
        guard !closed, choice != sort else { return }
        let previous = sort
        sort = choice
        do {
            try await settings.update(NotesSettings.self) { $0.sortOrder = choice }
            actionProblem = nil
        } catch {
            guard !closed else { return }
            actionProblem = "Could not save the sort order."
            let saved = try? await settings.value(NotesSettings.self).sortOrder
            if !closed, sort == choice { sort = saved ?? previous }
        }
    }

    // MARK: Discard

    /// Whether "Discard changes" is offered: a save of the open note failed and its draft is still unsaved. Never before
    /// a save has failed, so a draft is only dropped when the user can't keep it and chose to.
    var canDiscardChanges: Bool { !closed && saveFailed && hasUnsavedChanges }

    /// Whether discarding closes the editor rather than restoring text: the note has no saved text to go back to.
    var discardClosesEditor: Bool { savedBody.isEmpty }

    /// Drops the unsaved draft (the user has confirmed) and goes back to the last saved text. A note that never had text
    /// saved has nothing to go back to: the editor closes and the empty note is deleted, so no "New note" row is left.
    /// Waits for a write under way first: if that retry worked, nothing failed anymore, so nothing is discarded and text
    /// typed since is kept and saved as usual. Does nothing unless `canDiscardChanges`.
    func discardChanges() async {
        guard canDiscardChanges, let id = editingID else { return }
        pendingSave?.cancel()
        pendingSave = nil
        await lastWrite?.value
        guard !closed, editingID == id else { return }
        guard saveFailed else {
            // The save cancelled above is still owed for anything typed after the retry's text.
            if hasUnsavedChanges { scheduleSave() }
            return
        }
        // Typing during the wait scheduled a save of the draft being dropped; call it off so it never wakes for it.
        pendingSave?.cancel()
        pendingSave = nil
        saveFailed = false
        actionProblem = nil
        guard hasUnsavedChanges else { return }
        if discardClosesEditor {
            leaveEditor()
            do {
                try await repository.delete(id: id)
                notes.removeAll { $0.id == id }
            } catch {
                actionProblem = "Could not delete that note."
            }
            await refresh()
        } else {
            draft = savedBody
        }
    }

    /// Whether the editor may switch to another note now: the model is open and no draft would be replaced unsaved.
    /// Checked before and after each wait, since the user can type while one runs.
    private var canReplaceEditor: Bool { !closed && !hasUnsavedChanges }

    /// Back to the list, with nothing open. `editingID`'s `didSet` ends full screen and clears the Recents title.
    private func leaveEditor() {
        editingID = nil
        draft = ""
        savedBody = ""
    }

    /// Reads the list for the current query and sort. Runs each time the screen is built (after every unlock too) and
    /// whenever the query or sort changes, so it is safe to repeat. A result that comes back after the query or sort
    /// changed again is dropped, so a slow search never replaces a newer one.
    func refresh() async {
        guard !closed else { return }
        // A new model starts at the list while the shell may still show a title from the last run's open note.
        refreshShellPresence()
        let query = query
        let sort = sort
        do {
            let found = NotesSearch.isBlankQuery(query)
                ? try await repository.list(sortedBy: sort)
                : try await repository.search(query, sortedBy: sort)
            guard query == self.query, sort == self.sort, !closed else { return }
            notes = found
            listProblem = nil
        } catch {
            // A failure for a query or sort that has since changed, or after close, isn't this screen's problem anymore.
            guard query == self.query, sort == self.sort, !closed else { return }
            // Never show the error itself: it may hold note text.
            listProblem = "Could not read your notes."
        }
    }

    /// Makes an empty note and opens it.
    func create() async {
        await flush()
        guard canReplaceEditor else { return }
        do {
            let note = try await repository.create(body: "")
            guard canReplaceEditor else { return }
            show(note)
            await refresh()
        } catch {
            actionProblem = "Could not create a note."
        }
    }

    /// Opens a note from the list, after saving the one open now.
    func open(_ id: String) async {
        await flush()
        guard canReplaceEditor else { return }
        do {
            guard let note = try await repository.note(id: id) else {
                actionProblem = "That note was deleted."
                await refresh()
                return
            }
            guard canReplaceEditor else { return }
            show(note)
        } catch {
            actionProblem = "Could not open that note."
        }
    }

    // MARK: Destinations

    /// The note ID of the last destination followed, normalized, so `note:<lowercase>` and `note:<UPPERCASE>` are the
    /// same one. The shell keeps a screen's destination for as long as that screen is open, so a lock's rebuild hands the
    /// same one again; remembering it means the user who left the note isn't dragged back.
    private var followedNoteID: String?

    /// What the screen calls with its session's destination each time it is built. A `note:<ulid>` not yet followed opens
    /// that note through `open(_:)`: the open note's draft is written first, and if that fails the editor stays on the
    /// unsaved draft and the destination is dropped. A note that is gone shows "That note was deleted." where the screen
    /// is. A note already open is left as it is. nil (an opening from Home) forgets the last one, so a later route to the
    /// same note opens it again. A malformed destination does nothing; the shell doesn't pass one anyway.
    func follow(destination: String?) async {
        guard !closed else { return }
        guard let destination else {
            followedNoteID = nil
            return
        }
        guard let id = NoteDestination.noteID(from: destination), id != followedNoteID else { return }
        followedNoteID = id
        guard id != editingID else { return }
        await open(id)
    }

    /// Back to the list, after saving. A draft that couldn't be saved keeps the editor open, so it isn't lost.
    func closeEditor() async {
        await flush()
        guard !hasUnsavedChanges else { return }
        leaveEditor()
        await refresh()
    }

    /// What the editor calls on every change.
    func edit(_ text: String) {
        guard !closed, editingID != nil, text != draft else { return }
        draft = text
        scheduleSave()
    }

    /// Deletes a note (the user has confirmed). Deleting the open note drops its unsaved edits and returns to the list.
    func delete(_ id: String) async {
        if editingID == id {
            pendingSave?.cancel()
            pendingSave = nil
            await lastWrite?.value
        }
        guard !closed else { return }
        do {
            try await repository.delete(id: id)
            if editingID == id { leaveEditor() }
            notes.removeAll { $0.id == id }
            actionProblem = nil
        } catch {
            actionProblem = "Could not delete that note."
            // The note is still there with its unsaved edits: the save cancelled above must still happen.
            if !closed, editingID == id, hasUnsavedChanges { scheduleSave() }
        }
    }

    /// What the list's pin and unpin actions call. The note moves at once to where the saved order puts it (pinned notes
    /// first). A pin that can't be saved says so and leaves the list as it is saved.
    func setPinned(id: String, to pinned: Bool) async {
        guard !closed else { return }
        do {
            let saved = try await repository.setPinned(id: id, to: pinned)
            guard !closed else { return }
            if let index = notes.firstIndex(where: { $0.id == id }) {
                notes[index] = saved
                notes = sort.apply(notes)
            }
            actionProblem = nil
        } catch {
            guard !closed else { return }
            actionProblem = pinned ? "Could not pin that note." : "Could not unpin that note."
        }
    }

    /// Writes the draft now if it changed, after any write already under way. Safe to repeat; does nothing once closed.
    func flush() async {
        pendingSave?.cancel()
        pendingSave = nil
        let previous = lastWrite
        let write = Task { [weak self] in
            await previous?.value
            await self?.writeDraftIfChanged()
        }
        lastWrite = write
        await write.value
    }

    /// Called when the module lets this model go (`SessionScreenModel`'s `willDrop`, on a session change or `stop()`),
    /// after its last `flush()`: cancels the waiting save and refuses every later write.
    func close() {
        closed = true
        pendingSave?.cancel()
        pendingSave = nil
    }

    /// The text first, then the ID, so the shell hears the new note's title once the ID's `didSet` runs.
    private func show(_ note: Note) {
        draft = note.body
        savedBody = note.body
        editingID = note.id
        actionProblem = nil
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        let debounce = debounce
        let sleep = sleep
        pendingSave = Task { [weak self] in
            do { try await sleep(debounce) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    private func writeDraftIfChanged() async {
        guard !closed, let id = editingID, draft != savedBody else { return }
        let text = draft
        do {
            let saved = try await repository.updateBody(id: id, to: text)
            if editingID == id {
                savedBody = text
                saveFailed = false
            }
            if let index = notes.firstIndex(where: { $0.id == id }) {
                notes[index] = saved
                notes = sort.apply(notes)
            }
            actionProblem = nil
        } catch {
            if editingID == id { saveFailed = true }
            actionProblem = "Could not save this note."
        }
    }
}
