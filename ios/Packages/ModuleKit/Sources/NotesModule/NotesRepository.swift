import Foundation

/// One plain-text note. The title is derived from the body, never stored, so it can't disagree with what was typed.
struct Note: Identifiable, Hashable, Sendable {
    /// A canonical ULID.
    let id: String
    var body: String
    let createdAtMilliseconds: Int64
    var updatedAtMilliseconds: Int64
    /// Shown above every unpinned note, in either sort order. Not an edit: pinning leaves `updatedAtMilliseconds` alone.
    var pinned = false

    /// What a note with no text yet is called in the list.
    static let untitled = "New note"

    var title: String { Self.title(of: body) }

    /// The first line with something other than whitespace, trimmed; `untitled` when there is none. Reads only as far as
    /// that line, since the editor asks on every keystroke for the Recents title.
    static func title(of body: String) -> String {
        var start = body.startIndex
        while start < body.endIndex {
            let end = body[start...].firstIndex(where: \.isNewline) ?? body.endIndex
            let trimmed = body[start..<end].trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
            start = end < body.endIndex ? body.index(after: end) : end
        }
        return untitled
    }

    var preview: String { Self.preview(of: body) }

    /// The longest preview the list gets; the row shows one line of it anyway.
    static let maxPreviewLength = 200

    /// The text after the title's line, every run of whitespace and line breaks turned into one space, trimmed, and cut to
    /// `maxPreviewLength`. Empty when there is nothing after the title. Reads only about as far as it keeps, since every
    /// row asks for it each time the list is built.
    static func preview(of body: String) -> String {
        // Skip to the end of the title's line: the first line with something other than whitespace, as `title(of:)`.
        var start = body.startIndex
        var afterTitle: String.Index?
        while start < body.endIndex {
            let end = body[start...].firstIndex(where: \.isNewline) ?? body.endIndex
            if !body[start..<end].trimmingCharacters(in: .whitespaces).isEmpty {
                afterTitle = end
                break
            }
            start = end < body.endIndex ? body.index(after: end) : end
        }
        guard let afterTitle else { return "" }
        var preview = ""
        var length = 0
        var pendingSpace = false
        for character in body[afterTitle...] {
            if character.isWhitespace {
                pendingSpace = length > 0
                continue
            }
            if length + (pendingSpace ? 2 : 1) > maxPreviewLength { break }
            if pendingSpace {
                preview.append(" ")
                length += 1
                pendingSpace = false
            }
            preview.append(character)
            length += 1
        }
        return preview
    }
}

/// How the list is ordered. Public and `Codable` because it is part of `NotesSettings`, saved by its raw name: renaming a
/// case changes the saved settings' shape, which needs a settings version bump and a migration step.
public enum NoteSort: String, CaseIterable, Sendable, Codable {
    /// Last changed first. The default.
    case updated
    /// By title, in the order Finder uses (numbers by value, case ignored); ties fall back to last changed first.
    case title

    /// What the list's sort control and Settings > Notes call this order.
    var label: String {
        switch self {
        case .updated: "Last changed"
        case .title: "Title"
        }
    }

    /// Puts `notes` in this order, pinned notes first and then the rest, each group in this order. Both repositories use
    /// it, so the fake and SQLite agree.
    func apply(_ notes: [Note]) -> [Note] {
        notes.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            if self == .title {
                let order = lhs.title.localizedStandardCompare(rhs.title)
                if order != .orderedSame { return order == .orderedAscending }
            }
            if lhs.updatedAtMilliseconds != rhs.updatedAtMilliseconds { return lhs.updatedAtMilliseconds > rhs.updatedAtMilliseconds }
            // ULIDs sort by creation time, so the newer of two notes changed in the same millisecond comes first.
            return lhs.id > rhs.id
        }
    }
}

enum NotesRepositoryError: Error, Equatable {
    /// Used before `open()`.
    case notOpen
    /// Used after `close()`, which the module calls from `stop()`.
    case closed
    /// No note has this ID (deleted meanwhile, say).
    case notFound
    /// The file's `PRAGMA user_version` isn't the one this build (or a migration step) reads. The file is left exactly as
    /// it was.
    case unsupportedSchema(found: Int)
    /// The version is right but the `notes` table or one of its columns is missing. Left as it was.
    case damagedSchema
    /// A storage version with no migration step yet.
    case noMigrationStep(from: Int)
}

/// The module's storage port. The screen model and the module talk only to this, so tests swap in an in-memory fake and
/// the SQLite adapter can change without touching them. Every call but `open` and `close` throws `notOpen` before `open()`
/// and `closed` after `close()`.
protocol NotesRepository: Sendable {
    /// Opens the store, creating it when there is none. Safe to repeat while open; throws `closed` once closed.
    func open() async throws
    /// Waits for a call in progress, then refuses every later one. Safe in any state and when repeated.
    func close() async

    func list(sortedBy sort: NoteSort) async throws -> [Note]
    /// Notes whose body contains `text`, ignoring ASCII case. `%`, `_` and `\` match themselves.
    func search(_ text: String, sortedBy sort: NoteSort) async throws -> [Note]
    func note(id: String) async throws -> Note?
    func create(body: String) async throws -> Note
    /// Throws `notFound` when the note is gone.
    func updateBody(id: String, to body: String) async throws -> Note
    /// Pins or unpins a note, leaving its text and last-change time as they are. Throws `notFound` when the note is gone.
    func setPinned(id: String, to pinned: Bool) async throws -> Note
    /// Deleting a note that is already gone succeeds.
    func delete(id: String) async throws
}

/// The pieces of a search that both adapters share.
enum NotesSearch {
    /// `text` as a SQL `LIKE` pattern with `\` as the escape character, so `%`, `_` and `\` in what the user typed match
    /// those characters instead of acting as wildcards.
    ///
    /// It works on Unicode scalars, not Swift `Character`s: SQLite sees scalars, and a `%` followed by a combining mark
    /// (`"%\u{301}"`) is one `Character` that isn't equal to `"%"`, so a character-level check would leave the `%` bare.
    static func likePattern(for text: String) -> String {
        var escaped = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\\" || scalar == "%" || scalar == "_" { escaped.append("\\") }
            escaped.append(scalar)
        }
        return "%\(String(escaped))%"
    }

    /// Whether `body` contains `text` the way SQLite's `LIKE` decides it: A–Z match a–z, every other character only
    /// itself. The in-memory repository uses it, so the fake searches like the real store.
    static func matches(_ body: String, _ text: String) -> Bool {
        foldASCII(body).range(of: foldASCII(text), options: .literal) != nil
    }

    private static func foldASCII(_ text: String) -> String {
        var folded = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if ("A"..."Z").contains(scalar), let lower = Unicode.Scalar(scalar.value + 32) { folded.append(lower) } else { folded.append(scalar) }
        }
        return String(folded)
    }

    /// A query of only whitespace lists every note.
    static func isBlankQuery(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
