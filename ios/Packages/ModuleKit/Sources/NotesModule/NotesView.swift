import SwiftUI

/// The Notes screen: the list, or the open note's editor. Which one shows comes from the model, not from a pushed screen,
/// so a PIN lock (which builds this view again) comes back to the same place with the same draft.
struct NotesView: View {
    /// Owned by the module instance, so a plain property, never `@State`.
    var model: NotesScreenModel

    var body: some View {
        Group {
            if let id = model.editingID {
                NotesEditorView(model: model, noteID: id)
            } else {
                NotesListView(model: model)
            }
        }
        .navigationTitle("Notes")
        // Keyed to the model, the query and the sort: runs on every build (after every unlock) and on each change.
        .task(id: RefreshKey(model: ObjectIdentifier(model), query: model.query, sort: model.sort)) { await model.refresh() }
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
                Picker("Sort by", selection: $model.sort) {
                    Text("Last changed").tag(NoteSort.updated)
                    Text("Title").tag(NoteSort.title)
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
                            Text(note.title).font(.body).lineLimit(1)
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

    var body: some View {
        VStack(spacing: 0) {
            TextEditor(text: Binding(get: { model.draft }, set: { model.edit($0) }))
                .font(.body)
                .padding(.horizontal, 12)
                .accessibilityLabel("Note text")
                .accessibilityIdentifier("notesEditor")
            if let problem = model.problem {
                Text(problem).foregroundStyle(.red).padding(8).accessibilityIdentifier("notesProblem")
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
            ToolbarItem(placement: .primaryAction) {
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
