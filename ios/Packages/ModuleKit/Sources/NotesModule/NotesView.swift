import SwiftUI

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
        .navigationTitle("Notes")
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
                .accessibilityIdentifier("notesSort")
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
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.create() }
                } label: {
                    Label("New note", systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("notesNew")
            }
        }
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
            // Full screen hides the shell's navigation bar, and this toolbar with it, so the way out sits above the text,
            // never over it. Leading, clear of the shell's own handle at the top trailing corner.
            if model.isFullScreen {
                HStack {
                    fullScreenButton.labelStyle(.iconOnly).font(.title2)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            TextEditor(text: Binding(get: { model.draft }, set: { model.edit($0) }))
                .font(.body)
                .padding(.horizontal, 12)
                // The shell hides its bar while the keyboard is up; a swipe down puts the keyboard away and the bar back.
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
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    Task { await model.closeEditor() }
                } label: {
                    Label("All notes", systemImage: "list.bullet")
                }
                .accessibilityIdentifier("notesDone")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if !model.isFullScreen { fullScreenButton }
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("Delete note", systemImage: "trash")
                }
                .accessibilityIdentifier("notesDelete")
            }
        }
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

    /// One control, in the toolbar or on the editor, labelled from the shell's full screen, never a copy of it.
    private var fullScreenButton: some View {
        Button { model.toggleFullScreen() } label: {
            Label(
                model.isFullScreen ? "Leave full screen" : "Full screen",
                systemImage: model.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            )
        }
        .accessibilityIdentifier("notesFullScreen")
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
