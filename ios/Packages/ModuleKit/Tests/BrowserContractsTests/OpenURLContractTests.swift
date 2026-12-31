import Foundation
import Testing
import ModuleKit
import BrowserContracts

/// The OpenURL contract on its own (ISA-76): its permanent ID, its encoded shape, and the input rules every caller and the
/// Browser share. This target imports only the contract, so a caller (the Fixture, later Tasks and the agent) needs
/// nothing more.
struct OpenURLContractTests {
    private func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test func theIDIsPermanentAndVersioned() {
        #expect(OpenURL.id == CapabilityID("browser.open-url.v1"))
    }

    @Test func theInputEncodesAsURL() throws {
        let input = OpenURL.Input(url: URL(string: "https://example.com/a?b=1#c")!)
        #expect(try json(input) == #"{"url":"https://example.com/a?b=1#c"}"#)
        #expect(try JSONDecoder().decode(OpenURL.Input.self, from: Data(try json(input).utf8)) == input)
    }

    @Test func theOutputEncodesAsTabID() throws {
        let output = OpenURL.Output(tabID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        #expect(try json(output) == #"{"tabID":"01ARZ3NDEKTSV4RRFFQ69G5FAV"}"#)
        #expect(try JSONDecoder().decode(OpenURL.Output.self, from: Data(try json(output).utf8)) == output)
    }

    @Test func webAddressesWithAHostAreAccepted() throws {
        try OpenURL.Input(url: URL(string: "https://example.com")!).validate()
        try OpenURL.Input(url: URL(string: "http://127.0.0.1:8080/one")!).validate()
        try OpenURL.Input(url: URL(string: "HTTPS://Example.com/Path?q=a+b")!).validate()
        try OpenURL.Input(url: URL(string: "https://example.com/" + String(repeating: "a", count: OpenURL.Input.maxURLLength - 20))!).validate()
    }

    /// The Browser opens web pages only, as its own address field does: anything else would leave the app, do nothing,
    /// or run script in whatever page is open.
    @Test func otherSchemesAndAddressesWithoutAHostAreRefused() {
        for address in ["javascript:alert(1)", "JavaScript:alert(1)", "file:///etc/hosts", "mailto:me@example.com", "tel:123",
                        "about:blank", "data:text/html,hi", "ftp://example.com", "https:///path", "example.com", "/relative"] {
            #expect(throws: OpenURL.Failure.unsupportedURL, "\(address)") { try OpenURL.Input(url: URL(string: address)!).validate() }
        }
    }

    @Test func anAddressOverTheLimitIsTooLong() {
        let url = URL(string: "https://example.com/" + String(repeating: "a", count: OpenURL.Input.maxURLLength))!
        #expect(throws: OpenURL.Failure.urlTooLong) { try OpenURL.Input(url: url).validate() }
    }
}
