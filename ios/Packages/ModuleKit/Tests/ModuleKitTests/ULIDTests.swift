import Foundation
import Testing
import ModuleKit

/// ISA-69 moved `ULID` from the app into ModuleKit so modules can make record IDs; the app's own tests still cover it
/// through its callers. These pin the format here.
struct ULIDTests {
    @Test func newIDsAreCanonicalAndDistinct() throws {
        let ids = try (0..<200).map { _ in try ULID.new() }
        #expect(ids.allSatisfy(ULID.isCanonical))
        #expect(Set(ids).count == ids.count)
    }

    /// The first 10 characters are the millisecond time, so IDs from later milliseconds sort after earlier ones.
    @Test(.timeLimit(.minutes(1))) func theTimePrefixSortsByCreationTime() async throws {
        let first = try ULID.new()
        try await Task.sleep(for: .milliseconds(3))
        let second = try ULID.new()
        #expect(first.prefix(10) < second.prefix(10))
    }

    @Test func canonicalMeansTwentySixUppercaseCrockfordCharactersThatFitIn128Bits() {
        #expect(ULID.isCanonical("01ARZ3NDEKTSV4RRFFQ69G5FAV"))
        #expect(ULID.isCanonical("7ZZZZZZZZZZZZZZZZZZZZZZZZZ"))
        #expect(!ULID.isCanonical("8ZZZZZZZZZZZZZZZZZZZZZZZZZ"), "Over 128 bits")
        #expect(!ULID.isCanonical("01arz3ndektsv4rrffq69g5fav"), "Lowercase is normalized at the boundary, not here")
        #expect(!ULID.isCanonical("01ARZ3NDEKTSV4RRFFQ69G5FA"), "Too short")
        #expect(!ULID.isCanonical("01ARZ3NDEKTSV4RRFFQ69G5FAVX"), "Too long")
        #expect(!ULID.isCanonical("01ARZ3NDEKTSV4RRFFQ69G5FAI"), "I is not in the alphabet")
        #expect(!ULID.isCanonical(""))
    }
}
