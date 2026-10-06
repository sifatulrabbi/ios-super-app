import SwiftUI
import ModuleKit

/// The Notes screen: the list, or the open note's editor. Which one shows comes from the model, not from a pushed screen,
/// so a PIN lock (which builds this view again) comes back to the same place with the same draft.
struct NotesView: View {
    /// Owned by the module instance, so a plain property, never `@State`.
    var model: NotesScreenModel
    /// Where this opening of the screen should start (`note:<ulid>`), from the session; nil when opened from Home.
    var destination: String?

    var body: some View {
        Group {
            if let id = model.editingID {
                NotesEditorView(model: model, noteID: id)
            } else {
                NotesListView(model: model)
            }
        }
        // Keyed to the model, the query and the sort: runs on every build (after every unlock) and on each change, the
        // sort a save from Settings > Notes brings included.
        .task(id: RefreshKey(model: ObjectIdentifier(model), query: model.query, sort: model.sort)) { await model.refresh() }
        // Keyed to the model alone: reads the settings on every build, then follows each save until the screen goes.
        .task(id: ObjectIdentifier(model)) { await model.followSettings() }
        // Keyed to the model and the destination: the model follows each destination once (see `follow(destination:)`).
        .task(id: DestinationKey(model: ObjectIdentifier(model), destination: destination)) { await model.follow(destination: destination) }
    }

    private struct DestinationKey: Hashable {
        let model: ObjectIdentifier
        let destination: String?
    }

    private struct RefreshKey: Hashable {
        let model: ObjectIdentifier
        let query: String
        let sort: NoteSort
    }
}

struct NotesListView: View {
    @Bindable var model: NotesScreenModel

    var body: some View {
        List {
            Section {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search notes", text: $model.query)
                        .plainSearchInput()
                        .accessibilityLabel("Search notes")
                        .accessibilityIdentifier("notesSearch")
                }
                // Saves the setting: the same sort order Settings > Notes shows.
                Picker("Sort by", selection: Binding(get: { model.sort }, set: { choice in Task { await model.chooseSort(choice) } })) {
                    ForEach(NoteSort.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                // A menu, never a pushed list: there is no navigation stack to push onto (ISA-86).
                .pickerStyle(.menu)
                .accessibilityIdentifier("notesSort")
            } header: {
                ScreenTitle("Notes")
            }
            Section {
                if model.notes.isEmpty {
                    Text(NotesSearch.isBlankQuery(model.query) ? "No notes yet." : "No notes match.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("notesEmpty")
                }
                ForEach(model.notes) { note in
                    Button {
                        Task { await model.open(note.id) }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                if note.pinned {
                                    Image(systemName: "pin.fill")
                                        .font(.footnote)
                                        .foregroundStyle(.orange)
                                        .accessibilityLabel("Pinned")
                                }
                                Text(note.title).font(.body).lineLimit(1)
                            }
                            if let preview = model.previewText(for: note) {
                                Text(preview)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text(Date(timeIntervalSince1970: Double(note.updatedAtMilliseconds) / 1_000), format: .dateTime.day().month().year().hour().minute())
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("Opens the note")
                    .accessibilityIdentifier("notesRow.\(note.id)")
                    // A leading swipe, where iOS Notes keeps Pin.
                    .swipeActions(edge: .leading) {
                        Button {
                            Task { await model.setPinned(id: note.id, to: !note.pinned) }
                        } label: {
                            Label(note.pinned ? "Unpin" : "Pin", systemImage: note.pinned ? "pin.slash" : "pin")
                        }
                        .tint(.orange)
                        .accessibilityIdentifier("notesPin.\(note.id)")
                    }
                }
            }
            if let problem = model.problem {
                Text(problem).foregroundStyle(.red).accessibilityIdentifier("notesProblem")
            }
        }
        .accessibilityIdentifier("notesList")
        .shellBarButtons([NotesBarButtons.newNote(model)])
    }
}

/// Notes' buttons in the shell's navigation bar. Each calls the model and captures nothing else (see `ShellBarButton`).
enum NotesBarButtons {
    @MainActor static func newNote(_ model: NotesScreenModel) -> ShellBarButton {
        ShellBarButton(id: "notesNew", systemImage: "square.and.pencil", label: "New note") { Task { await model.create() } }
    }
}

struct NotesEditorView: View {
    var model: NotesScreenModel
    let noteID: String
    /// Whether the delete confirmation shows. Transient: a lock closes dialogs anyway.
    @State private var confirmingDelete = false
    /// Whether the discard confirmation shows. Transient, like the delete one.
    @State private var confirmingDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            TextEditor(text: Binding(get: { model.draft }, set: { model.edit($0) }))
                .font(.body)
                .padding(.horizontal, 12)
                // A swipe down puts the keyboard away (AUTHORING: text input must let the user dismiss the keyboard).
                .scrollDismissesKeyboard(.interactively)
                .accessibilityLabel("Note text")
                .accessibilityIdentifier("notesEditor")
            // The offer follows the unsaved draft (`canDiscardChanges`), not the message: another problem can replace
            // "Could not save this note." while the draft still can't be saved.
            if model.problem != nil || model.canDiscardChanges {
                HStack {
                    if let problem = model.problem {
                        Text(problem).foregroundStyle(.red).accessibilityIdentifier("notesProblem")
                    }
                    Spacer()
                    if model.canDiscardChanges {
                        Button("Discard changes", role: .destructive) { confirmingDiscard = true }
                            .accessibilityIdentifier("notesDiscard")
                    }
                }
                .padding(8)
            }
        }
        // The editor ends above the shell's floating bar: no typing behind it (Sifatul, ISA-86). A text view that touches
        // the bottom safe-area edge is laid out behind the bar with no bottom space for its text (ISA-70); one point keeps
        // it off that edge. `testTheShellBarNeverCoversTheNoteEditor` checks it.
        .padding(.bottom, 1)
        .shellBarButtons([
            NotesBarButtons.newNote(model),
            // Asks first; the dialog below does the delete.
            ShellBarButton(id: "notesDelete", systemImage: "trash", label: "Delete note") { confirmingDelete = true },
        ])
        // Back saves the note and shows the list; a note that can't be saved stays open with its problem.
        .shellBack(canGoBack: model.canGoBack) { Task { await model.goBack() } }
        .confirmationDialog("Delete this note?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete note", role: .destructive) { Task { await model.delete(noteID) } }
                .accessibilityIdentifier("notesConfirmDelete")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can't be undone.")
        }
        .confirmationDialog("Discard your changes?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { Task { await model.discardChanges() } }
                .accessibilityIdentifier("notesConfirmDiscard")
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text(model.discardClosesEditor
                ? "This note couldn't be saved. Discarding closes it, and what you typed is lost."
                : "This note couldn't be saved. Discarding puts back the last saved text, and what you typed since is lost.")
        }
    }
}

private extension View {
    /// No capitals or corrections in the search field. iOS only; the package also builds for macOS to run its tests.
    func plainSearchInput() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        autocorrectionDisabled()
        #endif
    }
}
