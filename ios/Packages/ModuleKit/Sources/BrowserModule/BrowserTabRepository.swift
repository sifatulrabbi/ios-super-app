import Foundation

/// One tab as it is saved: what a restore after a relaunch can reopen. Back and forward history is never saved (it is
/// kept in memory only, see `BrowserTab`), so the file holds no more than the open pages' addresses and titles.
struct SavedTab: Equatable, Sendable {
    /// The longest address kept. A longer one is saved as no address, so the tab comes back blank.
    static let maxURLLength = 8_192
    /// The longest title kept; a longer one is cut.
    static let maxTitleLength = 512

    /// A canonical ULID.
    let id: String
    /// nil for a blank tab, and for anything `storedURL(_:)` doesn't keep.
    let url: URL?
    let title: String

    /// Cleans what it is given, so every snapshot (the fake's and SQLite's alike) holds only what may be saved.
    init(id: String, url: URL?, title: String) {
        self.id = id
        self.url = Self.storedURL(url)
        self.title = String(title.prefix(Self.maxTitleLength))
    }

    /// Only `http` and `https` addresses are kept, with any user and password taken out; an `about:`, `data:` or `blob:`
    /// address, or one longer than `maxURLLength`, is not kept, so a page can't put a huge or private value in the file.
    static func storedURL(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.user = nil
        components.password = nil
        guard let stored = components.url, stored.absoluteString.count <= maxURLLength else { return nil }
        return stored
    }
}

/// Every tab, in the tabs window's order, and which one is selected.
struct SavedTabs: Equatable, Sendable {
    var tabs: [SavedTab]
    /// nil when there are no tabs, or the saved selection names no tab.
    var selectedID: String?

    static let empty = SavedTabs(tabs: [], selectedID: nil)
}

enum BrowserTabRepositoryError: Error, Equatable {
    /// Used before `open()`.
    case notOpen
    /// Used after `close()`, which the module calls from `stop()`.
    case closed
    /// The file's `PRAGMA user_version` isn't the one this build reads. The file is left exactly as it was.
    case unsupportedSchema(found: Int)
    /// The version is right but the `tabs` table or one of its columns is missing. Left as it was.
    case damagedSchema
}

/// Where the tabs are saved. The module and its screen talk only to this, so tests use an in-memory fake. Every call but
/// `open` and `close` throws `notOpen` before `open()` and `closed` after `close()`.
protocol BrowserTabRepository: Sendable {
    /// Opens the file, creating it when there is none. Safe to repeat while open; throws `closed` once closed.
    func open() async throws
    /// Waits for a call in progress, then refuses every later one. Safe in any state and when repeated.
    func close() async
    func load() async throws -> SavedTabs
    /// Replaces every saved tab with `tabs`, all at once: a failure leaves the last saved list as it was.
    func save(_ tabs: SavedTabs) async throws
}
