import Foundation

/// A search engine: where words typed in the search field or the "i" sheet's address go. B1 has one, fixed; B3 makes it a setting.
struct SearchEngine: Equatable, Sendable {
    /// The query is appended, percent-encoded.
    let queryPrefix: String

    static let duckDuckGo = SearchEngine(queryPrefix: "https://duckduckgo.com/?q=")

    /// Only unreserved characters stay as they are, so `+`, `&`, `#` and `=` reach the engine as typed.
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    func url(for query: String) -> URL? {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: Self.unreserved) else { return nil }
        return URL(string: queryPrefix + encoded)
    }
}

/// What the Browser does with what was typed in its address fields.
enum BrowserAddress {
    enum Resolution: Equatable {
        /// Nothing but whitespace: nothing happens.
        case empty
        /// A web address, or a search for the words typed.
        case load(URL)
        /// A scheme the Browser doesn't open (`javascript:`, `file:`, `mailto:` and the rest).
        case refused
    }

    /// - An `http:` or `https:` address with a host loads as typed; so does `about:blank`.
    /// - Text with no spaces that looks like a host (it has a dot, is `localhost`, or is `host:port`), with an optional
    ///   path, gets `https://` in front.
    /// - Any other scheme is refused.
    /// - Anything else is a search.
    static func resolve(_ typed: String, searchEngine: SearchEngine = .duckDuckGo) -> Resolution {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        let hasSpace = text.contains { $0.isWhitespace }
        if !hasSpace, let scheme = scheme(of: text), !(looksLikeHostAndPort(text) && looksLikeHost(text)) {
            switch scheme {
            case "http", "https":
                guard let url = URL(string: text), let host = url.host(), !host.isEmpty else { return .refused }
                return .load(url)
            case "about":
                return text.lowercased() == "about:blank" ? .load(URL(string: "about:blank")!) : .refused
            default:
                return .refused
            }
        }
        if !hasSpace, looksLikeHost(text), let url = URL(string: "https://" + text), url.host() != nil {
            return .load(url)
        }
        guard let url = searchEngine.url(for: text) else { return .refused }
        return .load(url)
    }

    /// The scheme, lowercased, when `text` starts with one (`letter *( letter / digit / + / - / . ) :`).
    private static func scheme(of text: String) -> String? {
        guard let match = text.firstMatch(of: /^([A-Za-z][A-Za-z0-9+.\-]*):/) else { return nil }
        return String(match.1).lowercased()
    }

    /// `localhost:8080`, `example.com:8443/path`: read as a scheme by URL parsing, but meant as a host and port. `tel:123`
    /// has the same shape, so the caller also checks that the part before the colon is a host.
    private static func looksLikeHostAndPort(_ text: String) -> Bool {
        text.wholeMatch(of: /[A-Za-z0-9.\-]+:[0-9]{1,5}([\/?#].*)?/) != nil
    }

    /// The part before any path, query or fragment is a host: dotted labels, `localhost`, or either with a port.
    private static func looksLikeHost(_ text: String) -> Bool {
        let host = text.prefix { !"/?#".contains($0) }
        let name = host.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard name.wholeMatch(of: /[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*/) != nil else { return false }
        return name.lowercased() == "localhost" || name.contains(".")
    }
}
