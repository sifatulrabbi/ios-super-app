import Foundation
import ModuleKit

/// Makes a plain-text note in Notes and answers with its ID. Notes provides it while it runs; a caller (the Fixture's
/// "Save to Notes" today, the Browser's "save page to note" later) depends on this target only, never on NotesModule.
///
/// Callers must handle `CapabilityError.unavailable(CreateNote.id)`: Notes may be turned off, failed, starting, or
/// stopping. Input Notes refuses comes back as a `CreateNote.Failure`.
///
/// Versioning: the ID is permanent. Adding an optional field to `Input` or `Output` keeps it, since an older caller leaves
/// the field out and it decodes as nil. Any change that would break a caller (a renamed or required field, a new
/// meaning) is a new contract type with a new ID (`notes.create-note.v2`), which Notes provides beside this one while
/// callers move.
///
/// Accepted trade-off: a note made just before Clear Data on Notes answers with its ID, and the clear then deletes it
/// with everything else. The caller holds an ID for a note that is gone; following `note:<id>` then says the note was
/// deleted. Clear Data is the user asking for exactly that, so nothing guards against it.
public enum CreateNote: ModuleAction {
    public static let id = CapabilityID("notes.create-note.v1")

    public struct Input: Codable, Sendable, Equatable {
        /// The longest body Notes takes, in characters.
        public static let maxBodyLength = 100_000
        /// The longest source address Notes keeps, in characters of `storedSourceAddress`. Generous on purpose: search
        /// results, tracking queries, and single-page apps' state make long addresses ordinary.
        public static let maxSourceURLLength = 65_536

        /// The note's text. Its first line with text becomes the note's title.
        public let body: String
        /// The page the note came from, kept on its own line after the body as `storedSourceAddress`.
        public let sourceURL: URL?

        public init(body: String, sourceURL: URL? = nil) {
            self.body = body
            self.sourceURL = sourceURL
        }

        /// Whether the body has something other than whitespace. Notes and `validate()` both use it.
        public var hasText: Bool { !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        /// The source as Notes keeps it: the URL's `absoluteString` with any user or password removed, so credentials
        /// never land in a note; otherwise exactly as given (no case folding, no reordering). nil without a source.
        public var storedSourceAddress: String? {
            guard let sourceURL else { return nil }
            guard sourceURL.user != nil || sourceURL.password != nil,
                  var components = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false)
            else { return sourceURL.absoluteString }
            components.user = nil
            components.password = nil
            return components.url?.absoluteString ?? sourceURL.absoluteString
        }

        /// The rules Notes applies, for a caller that wants to check before calling. A body of only whitespace needs a
        /// source. A source may be any absolute URL with a scheme (`https:`, `about:`, `file:`, `blob:` …) except
        /// `javascript:`, in any case; one with no scheme is refused too (`unsupportedSourceURL`). Its stored address
        /// must be at most `maxSourceURLLength` (`sourceURLTooLong`, so a caller can try again without it).
        public func validate() throws(Failure) {
            if !hasText, sourceURL == nil { throw .empty }
            if body.count > Self.maxBodyLength { throw .bodyTooLong }
            if let sourceURL {
                guard let scheme = sourceURL.scheme?.lowercased(), !scheme.isEmpty, scheme != "javascript" else { throw .unsupportedSourceURL }
                if (storedSourceAddress?.count ?? 0) > Self.maxSourceURLLength { throw .sourceURLTooLong }
            }
        }
    }

    public struct Output: Codable, Sendable, Equatable {
        /// The new note's canonical (uppercase) ULID.
        public let noteID: String

        public init(noteID: String) { self.noteID = noteID }
    }

    /// Why Notes refused or couldn't make the note. Holds no data: no text, no address, no storage error.
    public enum Failure: Error, Equatable, Sendable {
        /// No text and no source.
        case empty
        /// The body is longer than `Input.maxBodyLength`.
        case bodyTooLong
        /// The source is a `javascript:` URL or has no scheme; see `Input.validate()`.
        case unsupportedSourceURL
        /// The source's stored address is longer than `Input.maxSourceURLLength`. The same call without the source works.
        case sourceURLTooLong
        /// Notes couldn't write the note.
        case storageFailed
    }
}
