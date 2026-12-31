import Foundation
import ModuleKit

/// Opens a web address in a new Browser tab, selected, and shows the Browser on that tab, over whatever the user was on
/// (ISA-76, ISA-57). Answers with the new tab's ID; when calls overlap, the last one's tab is the one selected. The Browser
/// provides it while it runs; a caller (the Fixture's "Open in Browser" today, Tasks and the in-app agent later) depends
/// on this target only, never on BrowserModule.
///
/// Callers must handle `CapabilityError.unavailable(OpenURL.id)`: the Browser may be turned off, failed, starting, or
/// stopping, or the shell couldn't show it. Input the Browser refuses, or a tab it can't make, comes back as an
/// `OpenURL.Failure`. A caller that calls on a tap blocks a second tap while the call runs, so one tap makes one tab.
///
/// Versioning: the ID is permanent. Adding an optional field to `Input` or `Output` keeps it; any change that would break
/// a caller is a new contract type with a new ID (`browser.open-url.v2`), provided beside this one while callers move.
public enum OpenURL: ModuleAction {
    public static let id = CapabilityID("browser.open-url.v1")

    public struct Input: Codable, Sendable, Equatable {
        /// The longest address the Browser takes, in characters of `absoluteString`. Generous on purpose: search results
        /// and single-page apps make long addresses ordinary.
        public static let maxURLLength = 65_536

        /// The page to open.
        public let url: URL

        public init(url: URL) { self.url = url }

        /// The rules the Browser applies, for a caller that wants to check before calling: an `http:` or `https:` address
        /// (any case) with a host, as the Browser's own address field opens (`unsupportedURL` otherwise: no `javascript:`,
        /// `file:`, `about:`, `mailto:` or the rest), at most `maxURLLength` characters (`urlTooLong`).
        public func validate() throws(Failure) {
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host(), !host.isEmpty
            else { throw .unsupportedURL }
            if url.absoluteString.count > Self.maxURLLength { throw .urlTooLong }
        }
    }

    public struct Output: Codable, Sendable, Equatable {
        /// The new tab's canonical (uppercase) ULID.
        public let tabID: String

        public init(tabID: String) { self.tabID = tabID }
    }

    /// Why the Browser refused or couldn't open the address. Holds no data: no address, no storage error.
    public enum Failure: Error, Equatable, Sendable {
        /// Not a web address with a host; see `Input.validate()`.
        case unsupportedURL
        /// Longer than `Input.maxURLLength`.
        case urlTooLong
        /// The Browser already has as many tabs as it keeps (50); the user closes some first. Nothing was shown when the
        /// Browser's screen had read its tabs before the call; otherwise the Browser was shown on its selected tab first.
        case tabLimitReached
        /// The Browser couldn't make the tab: its saved tabs couldn't be read, or no tab ID could be made.
        case couldNotOpen
    }
}
