import Foundation

/// Why the Browser refused or couldn't do what an agent asked, shared by every capability here but OpenURL, which has its
/// own. The in-app agent reads the case's name (`String(describing:)`) as the reason, so each says what to do next; the
/// names are part of the contract. Holds no data: no address, no page text, no storage or script error.
///
/// A Browser that isn't running, or that the shell couldn't show, is `CapabilityError.unavailable` instead.
public enum BrowserActionFailure: Error, Equatable, Sendable {
    // MARK: Input refused, before anything is shown

    /// Nothing to search for.
    case emptyQuery
    /// Longer than `SearchWeb.Input.maxQueryLength`.
    case queryTooLong
    /// Not an `http:` or `https:` address with a host; see `OpenURL.Input.validate()`.
    case unsupportedURL
    /// Longer than `OpenURL.Input.maxURLLength`.
    case urlTooLong
    /// Outside `ReadPage.Input.textLengthRange`.
    case maxTextLengthOutOfRange
    /// Outside `ScreenshotPage.Input.widthRange`.
    case widthOutOfRange
    /// An element is named by exactly one of the ways the input offers; a blank one doesn't count.
    case needsExactlyOneTarget

    // MARK: The tab

    /// No open tab has that ID; ListTabs says which do.
    case noSuchTab
    /// The Browser already has as many tabs as it keeps; the user closes some first.
    case tabLimitReached
    /// The Browser couldn't make the tab: its saved tabs couldn't be read, or no tab ID could be made.
    case couldNotOpen
    /// The saved tabs couldn't be read, so none can be listed or used.
    case tabsUnreadable
    /// The tab shows the Browser's home screen, so it has no page: navigate it, or search.
    case noPageOpen
    /// The page is its tab's first.
    case nothingToGoBackTo

    // MARK: The page

    /// The page's web view isn't on screen: the app is locked, in the background, or showing something else.
    case pageNotOnScreen
    /// The page failed to load, or had nothing to act on after 15 seconds of loading.
    case pageNotLoaded
    /// Nothing on the page matches; read the page again for fresh refs.
    case noSuchElement
    /// The CSS selector isn't one the page's engine can read, or it asks about a `value` attribute, which could spell out a
    /// password. A `[value` inside quotes is fine, unless the selector also has a backslash, a comment, a line break or
    /// `url(`: use a ref or an id then.
    case invalidSelector
    /// The element is disabled.
    case elementDisabled
    /// The element takes no typed text.
    case elementNotEditable
    /// The list has no option with that text or value.
    case noSuchOption
    /// The field dropped the text, such as letters in a number field.
    case textNotAccepted
    /// The page's script engine gave no answer, or an unreadable one.
    case scriptFailed
    /// WebKit made no picture of the page.
    case snapshotFailed
}
