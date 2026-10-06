import Foundation
import Testing
@testable import BrowserModule

/// What a saved tab keeps of its page's address and title (ISA-75).
struct SavedTabTests {
    private let id = "01J9ZQ3M6V8X0B2C4D5E6F7G8H"

    @Test(arguments: ["http://example.com/a?b=c#d", "https://example.com", "HTTPS://EXAMPLE.COM/A"])
    func webAddressesAreKeptAsTheyAre(_ address: String) {
        let url = URL(string: address)!
        #expect(SavedTab(id: id, url: url, title: "").url == url)
    }

    @Test func aUserAndPasswordAreTakenOut() {
        let tab = SavedTab(id: id, url: URL(string: "https://user:secret@example.com/path?q=1")!, title: "")
        #expect(tab.url == URL(string: "https://example.com/path?q=1")!)
    }

    @Test(arguments: ["about:blank", "data:text/html,hi", "blob:https://example.com/1", "file:///etc/hosts", "javascript:alert(1)"])
    func otherSchemesAreNotKept(_ address: String) {
        #expect(SavedTab(id: id, url: URL(string: address)!, title: "").url == nil)
    }

    @Test func noAddressStaysNone() {
        #expect(SavedTab(id: id, url: nil, title: "").url == nil)
    }

    @Test func anAddressUpToTheLimitIsKeptAndALongerOneIsNot() {
        let prefix = "https://example.com/"
        let longest = URL(string: prefix + String(repeating: "a", count: SavedTab.maxURLLength - prefix.count))!
        let tooLong = URL(string: prefix + String(repeating: "a", count: SavedTab.maxURLLength - prefix.count + 1))!

        #expect(SavedTab(id: id, url: longest, title: "").url == longest)
        #expect(SavedTab(id: id, url: tooLong, title: "").url == nil)
    }

    @Test func aLongTitleIsCut() {
        let tab = SavedTab(id: id, url: nil, title: String(repeating: "t", count: SavedTab.maxTitleLength + 10))
        #expect(tab.title.count == SavedTab.maxTitleLength)
        #expect(SavedTab(id: id, url: nil, title: "Short").title == "Short")
    }
}
