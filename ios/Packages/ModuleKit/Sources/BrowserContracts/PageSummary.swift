import Foundation

/// The page a tab shows after an action on it.
public struct PageSummary: Codable, Sendable, Equatable {
    /// The tab's canonical (uppercase) ULID.
    public let tabID: String
    /// Left out when the tab has no page.
    public let url: URL?
    public let title: String

    public init(tabID: String, url: URL?, title: String) {
        self.tabID = tabID
        self.url = url
        self.title = title
    }
}
