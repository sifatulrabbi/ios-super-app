import Foundation
import Observation

/// The Notes screen's state for one session: the list, the search and sort, which note is open, and its draft. The module
/// holds it (see `NotesModule.screen`), so a PIN lock, which builds the screen again, finds the draft still there.
///
/// Saving: every edit restarts a short wait (`debounce`); when it ends, the draft is written. `flush()` writes at once; the
/// module calls it when the app goes to the background and when it stops. Writes run one after another, oldest first, so
/// an older draft never lands on top of a newer one. After `close()` nothing is written.
@MainActor @Observable final class NotesScreenModel {
    private let repository: any NotesRepository
    private let debounce: Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    /// The list as shown: matching `query`, in `sort` order.
    private(set) var notes: [Note] = []
    /// What the search field holds. `refresh()` applies it.
    var query = ""
    var sort = NoteSort.updated
    /// The note open in the editor, or nil for the list. Kept here, not in a pushed screen, so a lock comes back to it.
    private(set) var editingID: String?
    /// The open note's text as typed. Change it through `edit(_:)`, which schedules the save.
    private(set) var draft = ""
    /// Why the list couldn't be read; cleared by the next read that works.
    private(set) var listProblem: String?
    /// Why a save, create, open, or delete failed; cleared only by the next one that works, never by a list read, so a
    /// failed save stays on screen (a lock's rebuild refreshes the list) while its draft is still unsaved.
    private(set) var actionProblem: String?
    /// What the screen shows: short and data-free, the action's problem first.
    var problem: String? { actionProblem ?? listProblem }

    /// The open note's body as last saved, to tell whether `draft` still needs writing.
    private var savedBody = ""
    private var pendingSave: Task<Void, Never>?
    private var lastWrite: Task<Void, Never>?
    private var closed = false

    /// Touches no files. `sleep` is for tests, which hold the debounce open or skip it.
    init(
        repository: any NotesRepository,
        debounce: Duration = .milliseconds(800),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.repository = repository
        self.debounce = debounce
        self.sleep = sleep
    }

    /// Whether the open note has edits not yet written.
    var hasUnsavedChanges: Bool { editingID != nil && draft != savedBody }

    /// Whether the editor may switch to another note now: the model is open and no draft would be replaced unsaved.
    /// Checked before and after each wait, since the user can type while one runs.
    private var canReplaceEditor: Bool { !closed && !hasUnsavedChanges }

    /// Back to the list, with nothing open.
    private func resetEditor() {
        editingID = nil
        draft = ""
        savedBody = ""
    }

    /// Reads the list for the current query and sort. Runs each time the screen is built (after every unlock too) and
    /// whenever the query or sort changes, so it is safe to repeat. A result that comes back after the query or sort
    /// changed again is dropped, so a slow search never replaces a newer one.
    func refresh() async {
        guard !closed else { return }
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

    /// Back to the list, after saving. A draft that couldn't be saved keeps the editor open, so it isn't lost.
    func closeEditor() async {
        await flush()
        guard !hasUnsavedChanges else { return }
        resetEditor()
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
            if editingID == id { resetEditor() }
            notes.removeAll { $0.id == id }
            actionProblem = nil
        } catch {
            actionProblem = "Could not delete that note."
            // The note is still there with its unsaved edits: the save cancelled above must still happen.
            if !closed, editingID == id, hasUnsavedChanges { scheduleSave() }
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

    private func show(_ note: Note) {
        editingID = note.id
        draft = note.body
        savedBody = note.body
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
            if editingID == id { savedBody = text }
            if let index = notes.firstIndex(where: { $0.id == id }) {
                notes[index] = saved
                notes = sort.apply(notes)
            }
            actionProblem = nil
        } catch {
            actionProblem = "Could not save this note."
        }
    }
}
