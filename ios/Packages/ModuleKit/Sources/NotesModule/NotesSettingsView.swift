import Observation
import SwiftUI
import ModuleKit

/// Settings > Notes. A fresh model each time the shell builds the screen is fine (unlike the Notes screen's): the shell
/// pushes it below its own Settings, and a lock closes pushed screens, so it is never rebuilt with state to keep. Its
/// state is the saved settings, read when it appears. The open Notes list hears each save through `ModuleSettings.changes`.
@MainActor @Observable final class NotesSettingsModel {
    private let settings: ModuleSettings
    /// What the controls show: the defaults until `load()` reads the saved values, then the last value read or saved.
    private(set) var value = NotesSettings.defaultValue
    private(set) var problem: String?

    /// Reads nothing; the screen calls `load()`.
    init(settings: ModuleSettings) { self.settings = settings }

    func load() async {
        do {
            value = try await settings.value(NotesSettings.self)
            problem = nil
        } catch {
            problem = NotesSettings.unreadableMessage
        }
    }

    func setSortOrder(_ order: NoteSort) async {
        await save { $0.sortOrder = order }
    }

    func setShowPreview(_ on: Bool) async {
        await save { $0.showPreview = on }
    }

    /// Starts from what is saved, not this screen's copy, so a sort chosen in the list since this screen loaded is kept,
    /// and `ModuleSettings.update` runs one change at a time, so two quick changes here are both kept. A save that fails
    /// leaves the controls on the value last read or saved.
    private func save(_ change: @escaping @Sendable (inout NotesSettings.Value) -> Void) async {
        do {
            value = try await settings.update(NotesSettings.self, change)
            problem = nil
        } catch {
            problem = "Could not save Notes settings."
        }
    }
}

struct NotesSettingsView: View {
    /// Made for this screen alone (see `NotesSettingsModel`), so `@State` is right here.
    @State var model: NotesSettingsModel

    var body: some View {
        Form {
            Section {} header: { ScreenTitle("Notes") }
            Section {
                Picker("Sort notes by", selection: Binding(get: { model.value.sortOrder }, set: { order in Task { await model.setSortOrder(order) } })) {
                    ForEach(NoteSort.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("notesSettingsSort")
            } header: {
                Text("Sort notes by")
            } footer: {
                Text("The sort control in the notes list changes this too.")
            }
            Section {
                Toggle("Show a preview", isOn: Binding(get: { model.value.showPreview }, set: { on in Task { await model.setShowPreview(on) } }))
                    .accessibilityIdentifier("notesSettingsPreview")
            } footer: {
                Text("Shows a line of each note's text under its title.")
            }
            if let problem = model.problem {
                Text(problem).foregroundStyle(.red).accessibilityIdentifier("notesSettingsProblem")
            }
        }
        .task { await model.load() }
    }
}
