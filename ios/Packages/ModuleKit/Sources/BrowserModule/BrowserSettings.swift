import Foundation
import Synchronization
import ModuleKit

/// Where words typed in the search field or the "i" sheet's address go (ISA-76). The raw values are what is saved, so a
/// case is never renamed without a settings migration.
enum SearchEngine: String, Codable, CaseIterable, Sendable {
    case duckDuckGo
    case google
    case bing
    case brave
    case ecosia

    /// What Settings > Browser calls it.
    var name: String {
        switch self {
        case .duckDuckGo: "DuckDuckGo"
        case .google: "Google"
        case .bing: "Bing"
        case .brave: "Brave Search"
        case .ecosia: "Ecosia"
        }
    }

    /// The query is appended, percent-encoded.
    private var queryPrefix: String {
        switch self {
        case .duckDuckGo: "https://duckduckgo.com/?q="
        case .google: "https://www.google.com/search?q="
        case .bing: "https://www.bing.com/search?q="
        case .brave: "https://search.brave.com/search?q="
        case .ecosia: "https://www.ecosia.org/search?q="
        }
    }

    /// Only unreserved characters stay as they are, so `+`, `&`, `#` and `=` reach the engine as typed.
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    func url(for query: String) -> URL? {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: Self.unreserved) else { return nil }
        return URL(string: queryPrefix + encoded)
    }
}

/// The Browser's typed, shell-owned settings: the search engine. The format version lives here and nowhere else.
///
/// Version 1 is the first, so Browser keeps the protocol's default `migrate(from:payload:)`, which throws. Version 1's
/// shape is `{"searchEngine": "duckDuckGo" | "google" | "bing" | "brave" | "ecosia"}` (pinned by `BrowserSettingsTests`).
/// The home page is not a setting: the Browser's home is only its search field (ISA-86).
enum BrowserSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable {
        var searchEngine: SearchEngine
    }

    /// DuckDuckGo, the Browser's one engine before the setting, so no one's searches move on their own.
    static let defaultValue = Value(searchEngine: .duckDuckGo)
    static let schemaVersion = 1

    /// What Settings > Browser says when the saved settings can't be read. Never the error itself.
    static let unreadableMessage = "Could not read Browser settings."
}

/// The search engine in use while the Browser runs: read in `start()` (where a setting this build can't read fails the
/// start, on Home), then kept current with every save through the module's `ModuleSettings` (Settings > Browser), until
/// `stop()`. The screen reads it at each search, so a choice applies to the next one with no restart.
final class BrowserSearchEngineSetting: Sendable {
    private let state = Mutex<(engine: SearchEngine, follower: Task<Void, Never>?)>((BrowserSettings.defaultValue.searchEngine, nil))

    var current: SearchEngine { state.withLock { $0.engine } }

    /// Listens for saves before it reads, so a save between the two isn't missed. Throws what the read throws.
    func start(following settings: ModuleSettings) async throws {
        let changes = settings.changes(BrowserSettings.self)
        let saved = try await settings.value(BrowserSettings.self)
        // Set before the follower runs, so a save it hears (newer than the read, or the same) always lands last.
        state.withLock { $0.engine = saved.searchEngine }
        let follower = Task { [weak self] in
            for await value in changes {
                self?.state.withLock { $0.engine = value.searchEngine }
            }
        }
        let replaced = state.withLock { state in
            defer { state.follower = follower }
            return state.follower
        }
        replaced?.cancel()
    }

    /// Stops following saves. Safe without a start and when repeated.
    func stop() {
        let follower = state.withLock { state in
            defer { state.follower = nil }
            return state.follower
        }
        follower?.cancel()
    }
}
