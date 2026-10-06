import Foundation
import Testing
@testable import BrowserModule

/// What the Browser does with what was typed in its address fields. Searching uses the fixed default engine until B3 makes it a setting.
struct BrowserAddressTests {
    private func load(_ string: String) -> BrowserAddress.Resolution { .load(URL(string: string)!) }

    @Test(arguments: [
        ("example.com", "https://example.com"),
        ("  example.com/path?q=1  ", "https://example.com/path?q=1"),
        ("sub.example.co.uk", "https://sub.example.co.uk"),
        ("localhost", "https://localhost"),
        ("localhost:8080/one", "https://localhost:8080/one"),
        ("127.0.0.1:8080", "https://127.0.0.1:8080"),
        ("example.com:8443", "https://example.com:8443"),
    ])
    func anAddressWithoutASchemeGetsHTTPS(_ typed: String, _ expected: String) {
        #expect(BrowserAddress.resolve(typed) == load(expected))
    }

    @Test(arguments: ["http://example.com", "https://example.com/a", "HTTP://EXAMPLE.COM", "http://127.0.0.1:8080/one", "about:blank"])
    func webAddressesAreKept(_ typed: String) {
        #expect(BrowserAddress.resolve(typed) == load(typed))
    }

    @Test(arguments: ["swift concurrency", "hello", "what is 1+1?", "a&b=c#d", "example .com"])
    func wordsBecomeASearch(_ typed: String) throws {
        guard case let .load(url) = BrowserAddress.resolve(typed) else {
            Issue.record("\(typed) didn't become a search")
            return
        }
        #expect(url.host() == "duckduckgo.com")
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value)
        #expect(query == typed.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `+` would read as a space to the search engine, so it is encoded.
    @Test func aPlusSignIsSearchedForAsItself() {
        #expect(BrowserAddress.resolve("c++") == load("https://duckduckgo.com/?q=c%2B%2B"))
    }

    @Test(arguments: ["javascript:alert(1)", "JavaScript:alert(1)", "file:///etc/hosts", "data:text/html,hi", "mailto:a@example.com", "tel:123", "ftp://example.com", "about:config", "http://", "https:///path"])
    func otherSchemesAreRefused(_ typed: String) {
        #expect(BrowserAddress.resolve(typed) == .refused)
    }

    @Test(arguments: ["", "   ", "\n\t"])
    func blankInputDoesNothing(_ typed: String) {
        #expect(BrowserAddress.resolve(typed) == .empty)
    }
}
