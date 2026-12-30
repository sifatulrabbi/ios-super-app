import Foundation
import ModuleKit

// The capabilities that work on the Browser's tabs, for the in-app agent (ISA-106). OpenURL is the fifth, in its own file.
//
// Everywhere in this target: a `tabID` in an input may be in any case, and leaving it out means the selected tab. Callers
// handle `CapabilityError.unavailable` as for OpenURL. The IDs are permanent and versioned as OpenURL's notes say, and
// refusals come back as a `BrowserActionFailure`.

/// The Browser's tabs, in order. Shows nothing: the user stays where they are.
public enum ListTabs: ModuleAction {
    public static let id = CapabilityID("browser.list-tabs.v1")
    public typealias Failure = BrowserActionFailure

    public struct Input: Codable, Sendable, Equatable {
        public init() {}
    }

    public struct Output: Codable, Sendable, Equatable {
        /// Empty only before the Browser was first opened.
        public let tabs: [Tab]

        public init(tabs: [Tab]) { self.tabs = tabs }
    }

    public struct Tab: Codable, Sendable, Equatable {
        public let tabID: String
        /// What the tabs window calls it: the page's title, else its host, else "New Tab".
        public let title: String
        /// Left out for a tab on the Browser's home screen.
        public let url: URL?
        public let selected: Bool

        public init(tabID: String, title: String, url: URL?, selected: Bool) {
            self.tabID = tabID
            self.title = title
            self.url = url
            self.selected = selected
        }
    }
}

/// Searches the web in a new tab, selected, with the search engine chosen in Settings, and shows the Browser on it. The
/// words are always searched for, even when they look like an address; OpenURL opens addresses.
public enum SearchWeb: ModuleAction {
    public static let id = CapabilityID("browser.search.v1")
    public typealias Failure = BrowserActionFailure

    public struct Input: Codable, Sendable, Equatable {
        public static let maxQueryLength = 2_048

        public let query: String

        public init(query: String) { self.query = query }

        /// 1 to `maxQueryLength` characters, not all of them blank.
        public func validate() throws(BrowserActionFailure) {
            if query.allSatisfy(\.isWhitespace) { throw .emptyQuery }
            if query.count > Self.maxQueryLength { throw .queryTooLong }
        }
    }

    public struct Output: Codable, Sendable, Equatable {
        /// The new tab.
        public let tabID: String
        /// The results page's address. Its page may still be loading.
        public let url: URL

        public init(tabID: String, url: URL) {
            self.tabID = tabID
            self.url = url
        }
    }
}

/// Loads a web address in a tab that is already open, shows the Browser on it, and answers once the page loaded (or after
/// 15 seconds of loading). Works on a tab at the Browser's home screen too.
public enum NavigateTab: ModuleAction {
    public static let id = CapabilityID("browser.navigate.v1")
    public typealias Failure = BrowserActionFailure
    public typealias Output = PageSummary

    public struct Input: Codable, Sendable, Equatable {
        public let tabID: String?
        public let url: URL

        public init(tabID: String? = nil, url: URL) {
            self.tabID = tabID
            self.url = url
        }

        /// OpenURL's rules for the address.
        public func validate() throws(BrowserActionFailure) {
            do {
                try OpenURL.Input(url: url).validate()
            } catch .urlTooLong {
                throw .urlTooLong
            } catch {
                throw .unsupportedURL
            }
        }
    }
}

/// Goes back one page in a tab's history, showing the Browser on it. The tab's first page has nothing before it
/// (`nothingToGoBackTo`): unlike the user's Back, this never goes to the Browser's home screen.
public enum GoBack: ModuleAction {
    public static let id = CapabilityID("browser.go-back.v1")
    public typealias Failure = BrowserActionFailure
    public typealias Output = PageSummary

    public struct Input: Codable, Sendable, Equatable {
        public let tabID: String?

        public init(tabID: String? = nil) { self.tabID = tabID }
    }
}
