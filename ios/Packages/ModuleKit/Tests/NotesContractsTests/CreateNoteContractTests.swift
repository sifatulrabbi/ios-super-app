import Foundation
import Testing
import ModuleKit
import NotesContracts

/// The CreateNote contract on its own: its permanent ID, its encoded shape, and the input rules every caller and Notes
/// share. This target imports only the contract, so a caller (the Fixture, later the Browser) needs nothing more.
struct CreateNoteContractTests {
    private func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test func theIDIsPermanentAndVersioned() {
        #expect(CreateNote.id == CapabilityID("notes.create-note.v1"))
    }

    @Test func theInputEncodesAsBodyAndSourceURL() throws {
        let input = CreateNote.Input(body: "Read later", sourceURL: URL(string: "https://example.com/a?b=1"))
        #expect(try json(input) == #"{"body":"Read later","sourceURL":"https://example.com/a?b=1"}"#)
        #expect(try JSONDecoder().decode(CreateNote.Input.self, from: Data(try json(input).utf8)) == input)
    }

    /// An optional field a caller leaves out decodes as nil, which is why adding one keeps the contract's ID.
    @Test func anInputWithoutASourceURLLeavesTheKeyOutAndDecodesWithoutIt() throws {
        let input = CreateNote.Input(body: "Plain")
        #expect(try json(input) == #"{"body":"Plain"}"#)
        #expect(try JSONDecoder().decode(CreateNote.Input.self, from: Data(#"{"body":"Plain"}"#.utf8)) == input)
    }

    @Test func theOutputEncodesAsNoteID() throws {
        let output = CreateNote.Output(noteID: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        #expect(try json(output) == #"{"noteID":"01ARZ3NDEKTSV4RRFFQ69G5FAV"}"#)
        #expect(try JSONDecoder().decode(CreateNote.Output.self, from: Data(try json(output).utf8)) == output)
    }

    @Test func aBodyOrASourceURLIsEnough() throws {
        try CreateNote.Input(body: "Hello").validate()
        try CreateNote.Input(body: "", sourceURL: URL(string: "https://example.com")).validate()
        try CreateNote.Input(body: "Page", sourceURL: URL(string: "http://example.com/path#part")).validate()
        try CreateNote.Input(body: String(repeating: "a", count: CreateNote.Input.maxBodyLength)).validate()
    }

    @Test func aBlankBodyWithNoSourceURLIsEmpty() {
        #expect(throws: CreateNote.Failure.empty) { try CreateNote.Input(body: "").validate() }
        #expect(throws: CreateNote.Failure.empty) { try CreateNote.Input(body: " \n\t ").validate() }
    }

    @Test func aBodyOverTheLimitIsTooLong() {
        let long = String(repeating: "a", count: CreateNote.Input.maxBodyLength + 1)
        #expect(throws: CreateNote.Failure.bodyTooLong) { try CreateNote.Input(body: long).validate() }
    }

    /// Whatever page the Browser shows is a source: any absolute URL with a scheme, search results and long tracking
    /// queries, single-page apps' state, and `about:`, `file:`, `blob:` pages included (ISA-72 review). Refusing one
    /// would lose the whole note.
    @Test(arguments: [
        "https://example.com",
        "http://example.com/path#part",
        "HTTPS://Example.com/Path",
        "https://www.google.com/search?q=notes&oq=notes&sourceid=chrome&ie=UTF-8",
        "https://app.example.com/#/boards/42?view=list&filter=%7B%22open%22%3Atrue%7D",
        "https://example.com/?" + String(repeating: "utm_x=1&", count: 375),
        "about:blank",
        "file:///Users/me/page.html",
        "blob:https://example.com/550e8400-e29b-41d4-a716-446655440000",
        "mailto:someone@example.com",
        "ftp://example.com/file",
    ])
    func anyAbsoluteURLIsASource(_ raw: String) throws {
        try CreateNote.Input(body: "Page", sourceURL: #require(URL(string: raw))).validate()
    }

    @Test func aQueryOfThreeThousandCharactersIsAccepted() throws {
        let url = try #require(URL(string: "https://example.com/?q=" + String(repeating: "a", count: 3_000)))
        try CreateNote.Input(body: "", sourceURL: url).validate()
    }

    /// `javascript:` isn't a page and running it would be the only use of keeping it, so it is refused in any case.
    @Test(arguments: ["javascript:alert(1)", "JavaScript:void(0)", "JAVASCRIPT:x"])
    func javascriptIsRefusedInAnyCase(_ raw: String) throws {
        let url = try #require(URL(string: raw))
        #expect(throws: CreateNote.Failure.unsupportedSourceURL) { try CreateNote.Input(body: "Page", sourceURL: url).validate() }
    }

    /// A URL with no scheme (a relative reference) isn't an address Notes can keep.
    @Test func aURLWithoutASchemeIsRefused() throws {
        let url = try #require(URL(string: "page.html"))
        #expect(throws: CreateNote.Failure.unsupportedSourceURL) { try CreateNote.Input(body: "Page", sourceURL: url).validate() }
    }

    /// The limit is on the address as stored; at the limit it is kept, one over is its own failure, so a caller can try
    /// again without the source.
    @Test func theSourceLimitIsExactAndOneOverIsTooLong() throws {
        let start = "https://example.com/?q="
        let atLimit = try #require(URL(string: start + String(repeating: "a", count: CreateNote.Input.maxSourceURLLength - start.count)))
        #expect(atLimit.absoluteString.count == CreateNote.Input.maxSourceURLLength)
        try CreateNote.Input(body: "Page", sourceURL: atLimit).validate()

        let over = try #require(URL(string: atLimit.absoluteString + "a"))
        #expect(throws: CreateNote.Failure.sourceURLTooLong) { try CreateNote.Input(body: "Page", sourceURL: over).validate() }
        try CreateNote.Input(body: "Page").validate()
    }

    @Test func theLimitIsSixtyFiveThousandFiveHundredThirtySix() {
        #expect(CreateNote.Input.maxSourceURLLength == 65_536)
    }

    /// A user or password is removed before the address is kept, so credentials never land in a note.
    @Test(arguments: [
        ("https://user:secret@example.com/path?x=1", "https://example.com/path?x=1"),
        ("https://user@example.com/", "https://example.com/"),
        ("ftp://anon:pw@files.example.com/a", "ftp://files.example.com/a"),
    ])
    func credentialsAreRemovedFromTheStoredAddress(_ raw: String, _ stored: String) throws {
        let input = CreateNote.Input(body: "Page", sourceURL: try #require(URL(string: raw)))
        try input.validate()
        #expect(input.storedSourceAddress == stored)
        #expect(input.storedSourceAddress?.contains("secret") != true)
    }

    @Test func anAddressWithoutCredentialsIsStoredAsGiven() throws {
        let raw = "HTTPS://Example.com/Path?b=2&a=1#top"
        #expect(CreateNote.Input(body: "", sourceURL: URL(string: raw)).storedSourceAddress == raw)
        #expect(CreateNote.Input(body: "x").storedSourceAddress == nil)
    }

    @Test func hasTextIsSomethingOtherThanWhitespace() {
        #expect(CreateNote.Input(body: "a").hasText)
        #expect(!CreateNote.Input(body: " \n\t").hasText)
        #expect(!CreateNote.Input(body: "").hasText)
    }
}
