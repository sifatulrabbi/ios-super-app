import Foundation
import ModuleKit

// The capabilities that work on a tab's page, for the in-app agent (ISA-106). Each shows the Browser on that tab first, so
// the page is live and on screen, and waits up to 15 seconds for a load in progress.
//
// They run scripts in the page the user sees, in the account's own web data: a site the user is logged in to is read and
// acted on as that user. Only the page's main frame is reached, not the frames inside it.

/// Reads a page: its text, and the visible elements a caller can click or type into.
public enum ReadPage: ModuleAction {
    public static let id = CapabilityID("browser.read-page.v1")
    public typealias Failure = BrowserActionFailure

    public struct Input: Codable, Sendable, Equatable {
        public static let defaultMaxTextLength = 20_000
        public static let textLengthRange = 1...200_000

        public let tabID: String?
        /// Where the text is cut, in UTF-16 units; `defaultMaxTextLength` when left out.
        public let maxTextLength: Int?

        public init(tabID: String? = nil, maxTextLength: Int? = nil) {
            self.tabID = tabID
            self.maxTextLength = maxTextLength
        }

        public func validate() throws(BrowserActionFailure) {
            if let maxTextLength, !Self.textLengthRange.contains(maxTextLength) { throw .maxTextLengthOutOfRange }
        }
    }

    public struct Output: Codable, Sendable, Equatable {
        /// The most elements listed; later ones on the page are left out.
        public static let maxElements = 300

        public let tabID: String
        public let url: URL?
        public let title: String
        /// The page's visible text (`document.body.innerText`).
        public let text: String
        public let textTruncated: Bool
        /// In page order, scrolled out of view included, hidden ones not.
        public let elements: [Element]

        public init(tabID: String, url: URL?, title: String, text: String, textTruncated: Bool, elements: [Element]) {
            self.tabID = tabID
            self.url = url
            self.title = title
            self.text = text
            self.textTruncated = textTruncated
            self.elements = elements
        }
    }

    public struct Element: Codable, Sendable, Equatable {
        /// Names the element to ClickElement and TypeText until the page changes or is read again.
        public let ref: Int
        public let kind: Kind
        public let label: String
        /// A link's address. Text rather than a `URL`: pages hold ones that aren't valid.
        public let href: String?
        /// An `<input>`'s type.
        public let inputType: String?
        /// What a field holds, a list's chosen option, or `checked` / `unchecked`. Left out for a password
        /// field, also once "Show password" made it a text field, and for a field that says it holds a password. A page
        /// that puts a password anywhere else, in another field or in its text, isn't noticed.
        public let value: String?

        public init(ref: Int, kind: Kind, label: String, href: String? = nil, inputType: String? = nil, value: String? = nil) {
            self.ref = ref
            self.kind = kind
            self.label = label
            self.href = href
            self.inputType = inputType
            self.value = value
        }
    }

    public enum Kind: String, Codable, Sendable, CaseIterable {
        case link, button, input, textarea, select, checkbox, radio, other
    }
}

/// A picture of the part of a page that is on screen.
public enum ScreenshotPage: ModuleAction {
    public static let id = CapabilityID("browser.screenshot.v1")
    public typealias Failure = BrowserActionFailure

    public struct Input: Codable, Sendable, Equatable {
        public static let defaultWidth = 750
        public static let widthRange = 200...1_600

        public let tabID: String?
        /// The picture's width in pixels; `defaultWidth` when left out. The height follows the screen's shape.
        public let width: Int?

        public init(tabID: String? = nil, width: Int? = nil) {
            self.tabID = tabID
            self.width = width
        }

        public func validate() throws(BrowserActionFailure) {
            if let width, !Self.widthRange.contains(width) { throw .widthOutOfRange }
        }
    }

    public struct Output: Codable, Sendable, Equatable {
        public let tabID: String
        public let url: URL?
        public let title: String
        /// Always `image/jpeg` in this version.
        public let mimeType: String
        public let width: Int
        public let height: Int
        /// The picture; base64 in JSON.
        public let data: Data

        public init(tabID: String, url: URL?, title: String, mimeType: String = "image/jpeg", width: Int, height: Int, data: Data) {
            self.tabID = tabID
            self.url = url
            self.title = title
            self.mimeType = mimeType
            self.width = width
            self.height = height
            self.data = data
        }
    }
}

/// Clicks an element, scrolling it into view, and answers once the page settled: the navigation it started finished, or 2
/// seconds passed without one.
public enum ClickElement: ModuleAction {
    public static let id = CapabilityID("browser.click.v1")
    public typealias Failure = BrowserActionFailure
    public typealias Output = PageSummary

    /// Exactly one of `ref` (from the latest ReadPage of that tab), `selector` (CSS, without `[value]`), and `text` (an element's label or
    /// visible text, in any case; a whole match wins over part of one).
    public struct Input: Codable, Sendable, Equatable {
        public let tabID: String?
        public let ref: Int?
        public let selector: String?
        public let text: String?

        public init(tabID: String? = nil, ref: Int? = nil, selector: String? = nil, text: String? = nil) {
            self.tabID = tabID
            self.ref = ref
            self.selector = selector
            self.text = text
        }

        public func validate() throws(BrowserActionFailure) {
            guard [ref != nil, selector.isGiven, text.isGiven].count(where: { $0 }) == 1 else { throw .needsExactlyOneTarget }
        }
    }
}

/// Replaces what a field holds with `text`, the way typing would, so pages that track their fields notice. On a list
/// (`<select>`) it chooses the option with that text or value. Answers once the page settled, as ClickElement does.
public enum TypeText: ModuleAction {
    public static let id = CapabilityID("browser.type-text.v1")
    public typealias Failure = BrowserActionFailure
    public typealias Output = PageSummary

    /// Exactly one of `ref` (from the latest ReadPage of that tab) and `selector` (CSS, without `[value]`).
    public struct Input: Codable, Sendable, Equatable {
        public let tabID: String?
        public let ref: Int?
        public let selector: String?
        /// May be empty, which clears the field.
        public let text: String
        /// Then presses Enter, which submits the form the field is in unless the page handles the key itself.
        public let submit: Bool?

        public init(tabID: String? = nil, ref: Int? = nil, selector: String? = nil, text: String, submit: Bool? = nil) {
            self.tabID = tabID
            self.ref = ref
            self.selector = selector
            self.text = text
            self.submit = submit
        }

        public func validate() throws(BrowserActionFailure) {
            guard [ref != nil, selector.isGiven].count(where: { $0 }) == 1 else { throw .needsExactlyOneTarget }
        }
    }
}

private extension String? {
    var isGiven: Bool { !(self ?? "").allSatisfy(\.isWhitespace) }
}
