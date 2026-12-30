import Observation
import SwiftUI
import ModuleKit

/// Settings > Browser: the search engine (ISA-76). A fresh model each time the shell builds the screen is fine (unlike the
/// Browser screen's): its state is the saved settings, read when it appears, and every change is saved at once. The
/// running Browser hears each save through `ModuleSettings.changes` (`BrowserSearchEngineSetting`).
@MainActor @Observable final class BrowserSettingsModel {
    private let settings: ModuleSettings
    /// What the picker shows: the default until `load()` reads the saved value, then the last value read or saved.
    private(set) var value = BrowserSettings.defaultValue
    private(set) var problem: String?

    /// Reads nothing; the screen calls `load()`.
    init(settings: ModuleSettings) { self.settings = settings }

    func load() async {
        do {
            value = try await settings.value(BrowserSettings.self)
            problem = nil
        } catch {
            problem = BrowserSettings.unreadableMessage
        }
    }

    /// Saves through `ModuleSettings.update`, one change at a time, so two quick choices are both applied in order. A save
    /// that fails (settings it couldn't read are never replaced) leaves the picker on the value last read or saved.
    func choose(_ engine: SearchEngine) async {
        do {
            value = try await settings.update(BrowserSettings.self) { $0.searchEngine = engine }
            problem = nil
        } catch {
            problem = "Could not save Browser settings."
        }
    }
}

struct BrowserSettingsView: View {
    /// Made for this screen alone (see `BrowserSettingsModel`), so `@State` is right here.
    @State var model: BrowserSettingsModel

    var body: some View {
        Form {
            Section {} header: { ScreenTitle("Browser") }
            Section {
                // Inline: a picker that pushes would need a navigation stack, which module screens don't have.
                Picker("Search engine", selection: Binding(get: { model.value.searchEngine }, set: { engine in Task { await model.choose(engine) } })) {
                    ForEach(SearchEngine.allCases, id: \.self) { engine in
                        Text(engine.name).tag(engine).accessibilityIdentifier("browserSearchEngine.\(engine.rawValue)")
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .accessibilityIdentifier("browserSettingsSearchEngine")
            } header: {
                Text("Search engine")
            } footer: {
                Text("Words typed in the Browser's search field or address go to this search engine.")
            }
            if let problem = model.problem {
                Text(problem).foregroundStyle(.red).accessibilityIdentifier("browserSettingsProblem")
            }
        }
        .task { await model.load() }
    }
}

/// Settings > Browser: the search engine.
extension BrowserModule: ShellModuleSettingsUI {
    /// A fresh model each time is fine here, unlike `makeRootView`: see `BrowserSettingsModel`.
    @MainActor public func makeSettingsView() -> AnyView {
        AnyView(BrowserSettingsView(model: BrowserSettingsModel(settings: context.settings)))
    }
}
