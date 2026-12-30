import Foundation
import Testing
import ModuleKit
import BrowserContracts

/// The agent's Browser contracts on their own (ISA-106): permanent IDs, the exact JSON the terminal bridge and the
/// `superapp` CLI speak (spec section 3), and the input rules.
struct BrowserActionContractTests {
    private let tab = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    private let page = URL(string: "https://example.com/a?b=1")!

    /// The value encodes as exactly `json` (keys sorted), and `json` decodes back to it.
    private func expect<T: Codable & Equatable>(_ value: T, is json: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(String(decoding: try encoder.encode(value), as: UTF8.self) == json, sourceLocation: sourceLocation)
        #expect(try JSONDecoder().decode(T.self, from: Data(json.utf8)) == value, sourceLocation: sourceLocation)
    }

    @Test func theIDsArePermanentAndVersioned() {
        #expect([ListTabs.id, SearchWeb.id, NavigateTab.id, GoBack.id, ReadPage.id, ScreenshotPage.id, ClickElement.id, TypeText.id].map(\.rawValue) == [
            "browser.list-tabs.v1", "browser.search.v1", "browser.navigate.v1", "browser.go-back.v1",
            "browser.read-page.v1", "browser.screenshot.v1", "browser.click.v1", "browser.type-text.v1",
        ])
    }

    @Test func listTabs() throws {
        try expect(ListTabs.Input(), is: "{}")
        try expect(
            ListTabs.Output(tabs: [ListTabs.Tab(tabID: tab, title: "A", url: page, selected: true), ListTabs.Tab(tabID: tab, title: "New Tab", url: nil, selected: false)]),
            is: #"{"tabs":[{"selected":true,"tabID":"\#(tab)","title":"A","url":"https://example.com/a?b=1"},{"selected":false,"tabID":"\#(tab)","title":"New Tab"}]}"#
        )
    }

    @Test func search() throws {
        try expect(SearchWeb.Input(query: "swift 6"), is: #"{"query":"swift 6"}"#)
        try expect(SearchWeb.Output(tabID: tab, url: page), is: #"{"tabID":"\#(tab)","url":"https://example.com/a?b=1"}"#)
    }

    @Test func navigateAndGoBack() throws {
        try expect(NavigateTab.Input(tabID: tab, url: page), is: #"{"tabID":"\#(tab)","url":"https://example.com/a?b=1"}"#)
        try expect(NavigateTab.Input(url: page), is: #"{"url":"https://example.com/a?b=1"}"#)
        try expect(GoBack.Input(tabID: tab), is: #"{"tabID":"\#(tab)"}"#)
        try expect(GoBack.Input(), is: "{}")
        try expect(NavigateTab.Output(tabID: tab, url: page, title: "A"), is: #"{"tabID":"\#(tab)","title":"A","url":"https://example.com/a?b=1"}"#)
        try expect(PageSummary(tabID: tab, url: nil, title: ""), is: #"{"tabID":"\#(tab)","title":""}"#)
    }

    @Test func readPage() throws {
        try expect(ReadPage.Input(tabID: tab, maxTextLength: 500), is: #"{"maxTextLength":500,"tabID":"\#(tab)"}"#)
        try expect(ReadPage.Input(), is: "{}")
        try expect(
            ReadPage.Output(tabID: tab, url: page, title: "A", text: "Hi", textTruncated: false, elements: [
                ReadPage.Element(ref: 1, kind: .link, label: "Home", href: "/x"),
                ReadPage.Element(ref: 2, kind: .input, label: "Email", inputType: "email", value: "a@b.c"),
            ]),
            is: #"{"elements":[{"href":"/x","kind":"link","label":"Home","ref":1},{"inputType":"email","kind":"input","label":"Email","ref":2,"value":"a@b.c"}],"tabID":"\#(tab)","text":"Hi","textTruncated":false,"title":"A","url":"https://example.com/a?b=1"}"#
        )
        #expect(ReadPage.Kind.allCases.map(\.rawValue) == ["link", "button", "input", "textarea", "select", "checkbox", "radio", "other"])
    }

    @Test func screenshot() throws {
        try expect(ScreenshotPage.Input(tabID: tab, width: 750), is: #"{"tabID":"\#(tab)","width":750}"#)
        try expect(
            ScreenshotPage.Output(tabID: tab, url: page, title: "A", width: 750, height: 1624, data: Data([0xFF, 0xD8, 0xFF])),
            is: #"{"data":"/9j/","height":1624,"mimeType":"image/jpeg","tabID":"\#(tab)","title":"A","url":"https://example.com/a?b=1","width":750}"#
        )
    }

    @Test func clickAndTypeText() throws {
        try expect(ClickElement.Input(tabID: tab, ref: 3), is: #"{"ref":3,"tabID":"\#(tab)"}"#)
        try expect(ClickElement.Input(selector: "#go"), is: ##"{"selector":"#go"}"##)
        try expect(ClickElement.Input(text: "Sign in"), is: #"{"text":"Sign in"}"#)
        try expect(TypeText.Input(tabID: tab, ref: 3, text: "hi", submit: true), is: #"{"ref":3,"submit":true,"tabID":"\#(tab)","text":"hi"}"#)
        try expect(TypeText.Input(selector: "#q", text: ""), is: ##"{"selector":"#q","text":""}"##)
    }

    /// An agent may send `null` for a field it leaves out.
    @Test func nullMeansLeftOut() throws {
        let input = try JSONDecoder().decode(ClickElement.Input.self, from: Data(#"{"tabID":null,"ref":4,"selector":null,"text":null}"#.utf8))
        #expect(input == ClickElement.Input(ref: 4))
    }

    // MARK: Input rules

    @Test func aQueryIsOneTo2048CharactersAndNotBlank() throws {
        try SearchWeb.Input(query: "a").validate()
        try SearchWeb.Input(query: String(repeating: "a", count: 2_048)).validate()
        #expect(throws: BrowserActionFailure.emptyQuery) { try SearchWeb.Input(query: "").validate() }
        #expect(throws: BrowserActionFailure.emptyQuery) { try SearchWeb.Input(query: " \n").validate() }
        #expect(throws: BrowserActionFailure.queryTooLong) { try SearchWeb.Input(query: String(repeating: "a", count: 2_049)).validate() }
    }

    @Test func navigateTakesTheAddressesOpenURLDoes() throws {
        try NavigateTab.Input(url: page).validate()
        for address in ["javascript:alert(1)", "file:///etc/hosts", "about:blank", "example.com"] {
            #expect(throws: BrowserActionFailure.unsupportedURL, "\(address)") { try NavigateTab.Input(url: URL(string: address)!).validate() }
        }
        let long = URL(string: "https://example.com/" + String(repeating: "a", count: 65_536))!
        #expect(throws: BrowserActionFailure.urlTooLong) { try NavigateTab.Input(url: long).validate() }
    }

    @Test func textLengthAndWidthHaveRanges() throws {
        for length in [nil, 1, 200_000] { try ReadPage.Input(maxTextLength: length).validate() }
        for length in [-1, 0, 200_001] {
            #expect(throws: BrowserActionFailure.maxTextLengthOutOfRange) { try ReadPage.Input(maxTextLength: length).validate() }
        }
        for width in [nil, 200, 1_600] { try ScreenshotPage.Input(width: width).validate() }
        for width in [0, 199, 1_601] {
            #expect(throws: BrowserActionFailure.widthOutOfRange) { try ScreenshotPage.Input(width: width).validate() }
        }
    }

    @Test func anElementIsNamedExactlyOneWay() throws {
        try ClickElement.Input(ref: 1).validate()
        try ClickElement.Input(selector: "a").validate()
        try ClickElement.Input(text: "Go").validate()
        for input in [ClickElement.Input(), ClickElement.Input(ref: 1, text: "Go"), ClickElement.Input(ref: 1, selector: "a", text: "Go"), ClickElement.Input(text: " "), ClickElement.Input(selector: "")] {
            #expect(throws: BrowserActionFailure.needsExactlyOneTarget, "\(input)") { try input.validate() }
        }
        try TypeText.Input(ref: 1, text: "").validate()
        try TypeText.Input(selector: "a", text: "x").validate()
        for input in [TypeText.Input(text: "x"), TypeText.Input(ref: 1, selector: "a", text: "x")] {
            #expect(throws: BrowserActionFailure.needsExactlyOneTarget, "\(input)") { try input.validate() }
        }
    }

    /// The agent reads the reason as the case's name.
    @Test func aFailureDescribesItselfAsItsName() {
        #expect(String(describing: BrowserActionFailure.noSuchElement) == "noSuchElement")
        #expect(String(describing: BrowserActionFailure.noSuchTab) == "noSuchTab")
    }
}
