import Foundation
import Testing
import ModuleKit
@testable import BrowserModule

/// The search engine setting (ISA-76): its saved shape, each engine's search address, Settings > Browser, and the screen
/// searching with whatever is saved, a save made while the Browser runs included.
@MainActor struct BrowserSettingsTests {
    private func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// Version 1's shape, pinned: renaming a case changes what is saved, and would need a settings migration.
    @Test func versionOneSavesTheEngineByName() throws {
        #expect(BrowserSettings.schemaVersion == 1)
        #expect(try json(BrowserSettings.defaultValue) == #"{"searchEngine":"duckDuckGo"}"#)
        #expect(SearchEngine.allCases.map(\.rawValue) == ["duckDuckGo", "google", "bing", "brave", "ecosia"])
        let decoded = try JSONDecoder().decode(BrowserSettings.Value.self, from: Data(#"{"searchEngine":"brave"}"#.utf8))
        #expect(decoded.searchEngine == .brave)
    }

    /// DuckDuckGo stays the default: it was the Browser's only engine before the setting, so nobody's searches move.
    @Test func duckDuckGoIsTheDefault() {
        #expect(BrowserSettings.defaultValue.searchEngine == .duckDuckGo)
    }

    @Test(arguments: [
        (SearchEngine.duckDuckGo, "https://duckduckgo.com/?q=a%20b%26c%2B1", "DuckDuckGo"),
        (.google, "https://www.google.com/search?q=a%20b%26c%2B1", "Google"),
        (.bing, "https://www.bing.com/search?q=a%20b%26c%2B1", "Bing"),
        (.brave, "https://search.brave.com/search?q=a%20b%26c%2B1", "Brave Search"),
        (.ecosia, "https://www.ecosia.org/search?q=a%20b%26c%2B1", "Ecosia"),
    ])
    func eachEngineSearchesForTheWordsAsTyped(engine: SearchEngine, address: String, name: String) {
        #expect(engine.url(for: "a b&c+1")?.absoluteString == address)
        #expect(BrowserAddress.resolve("a b&c+1", searchEngine: engine) == .load(URL(string: address)!))
        #expect(engine.name == name)
    }

    @Test(.timeLimit(.minutes(1))) func theScreenSearchesWithTheEngineItIsGiven() async throws {
        var engine = SearchEngine.google
        let model = BrowserScreenModel(
            engine: FakeBrowserEngine(), writer: BrowserTabWriter(repository: try await openRepository()),
            shell: ShellInteraction(setBadge: { _ in }, returnHome: {}), searchEngine: { engine }
        )
        await model.load()

        model.addressDraft = "swift testing"
        model.submitAddress()
        #expect(model.addressDraft == "https://www.google.com/search?q=swift%20testing")

        engine = .bing
        model.addressDraft = "swift testing"
        model.submitAddress()
        #expect(model.addressDraft == "https://www.bing.com/search?q=swift%20testing", "Read at each search")
    }

    // MARK: Through the module

    /// The module's screen model for session S1, loaded.
    private func loadedScreen(_ module: BrowserModule) async -> BrowserScreenModel {
        let model = module.screen.model(for: ModuleSession(id: "S1"))
        await model.load()
        return model
    }

    @Test(.timeLimit(.minutes(1))) func theStartReadsTheSavedEngineAndTheScreenSearchesWithIt() async throws {
        let services = try TestServices()
        let context = services.context()
        try await context.settings.set(BrowserSettings.Value(searchEngine: .ecosia), for: BrowserSettings.self)
        let module = BrowserModule(context: context, engine: FakeBrowserEngine(), repository: InMemoryBrowserTabRepository())
        try await module.start()

        let model = await loadedScreen(module)
        model.addressDraft = "trees"
        model.submitAddress()

        #expect(model.addressDraft == "https://www.ecosia.org/search?q=trees")
        await module.stop()
    }

    /// A choice made in Settings > Browser while the Browser runs applies to the next search, no restart.
    @Test(.timeLimit(.minutes(1))) func aSaveFromSettingsAppliesToTheNextSearch() async throws {
        let services = try TestServices()
        let context = services.context()
        let module = BrowserModule(context: context, engine: FakeBrowserEngine(), repository: InMemoryBrowserTabRepository())
        try await module.start()
        let model = await loadedScreen(module)

        let settings = BrowserSettingsModel(settings: context.settings)
        await settings.load()
        await settings.choose(.brave)
        #expect(settings.value.searchEngine == .brave)

        #expect(await eventually {
            model.addressDraft = "query"
            model.submitAddress()
            return model.addressDraft == "https://search.brave.com/search?q=query"
        })
        await module.stop()
    }

    /// Settings saved by a newer build are refused at the start, on Home with Retry, and left exactly as they were.
    @Test(.timeLimit(.minutes(1))) func settingsFromANewerBuildFailTheStartAndStayUntouched() async throws {
        let services = try TestServices()
        let storage = MemorySettingsStorage()
        let newer = StoredModuleSettings(schemaVersion: 2, payload: Data(#"{"searchEngine":"kagi"}"#.utf8))
        try await storage.save(newer)
        let context = services.context(settings: ModuleSettings(storage: storage))
        let module = BrowserModule(context: context, engine: FakeBrowserEngine(), repository: InMemoryBrowserTabRepository())

        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: 2, expected: 1)) { try await module.start() }
        await module.stop()

        #expect(try await storage.load() == newer)
        #expect(services.capabilities.registered.isEmpty, "A failed start offers nothing")
    }

    @Test(.timeLimit(.minutes(1))) func settingsShowWhatIsSavedAndSayWhenTheyCannotBeRead() async throws {
        let services = try TestServices()
        let context = services.context()
        try await context.settings.set(BrowserSettings.Value(searchEngine: .google), for: BrowserSettings.self)
        let model = BrowserSettingsModel(settings: context.settings)
        #expect(model.value == BrowserSettings.defaultValue, "Nothing read before load")

        await model.load()
        #expect(model.value.searchEngine == .google)
        #expect(model.problem == nil)

        let storage = MemorySettingsStorage()
        try await storage.save(StoredModuleSettings(schemaVersion: 1, payload: Data("not json".utf8)))
        let unreadable = BrowserSettingsModel(settings: ModuleSettings(storage: storage))
        await unreadable.load()
        #expect(unreadable.problem == "Could not read Browser settings.")
        await unreadable.choose(.bing)
        #expect(unreadable.problem == "Could not save Browser settings.", "Nothing it couldn't read is replaced")
        #expect(try await storage.load()?.payload == Data("not json".utf8))
    }
}
