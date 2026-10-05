import Foundation
import Testing
@testable import BrowserModule

/// The store's identifier is the first 16 bytes of SHA-256("browser-store|" + the workspace ID), as raw bytes. The vectors
/// were computed outside Swift (`shasum -a 256` and Python's `hashlib`), so a change to the derivation can't pass by
/// changing both sides at once.
struct BrowserStoreIDTests {
    static let workspaceA = "01J9ZQ3M6V8X0B2C4D5E6F7G8H"
    static let workspaceB = "01J9ZQ3M6V8X0B2C4D5E6F7G8J"

    @Test func matchesTheFixedTestVectors() throws {
        #expect(try BrowserStoreID.uuid(forWorkspaceID: Self.workspaceA) == UUID(uuidString: "D1D34229-EEEB-B778-6776-E76FF20FDF64"))
        #expect(try BrowserStoreID.uuid(forWorkspaceID: Self.workspaceB) == UUID(uuidString: "69D30828-F3FF-E703-DB64-80098760BA82"))
    }

    /// The repo's ULID rule: case is normalized at the boundary. Hashing the lowercase text as is would give
    /// `EE33DB0A-…`, a second store for the same account that no cleanup would ever find.
    @Test func aLowercaseWorkspaceIDReachesTheSameStore() throws {
        let lowercase = try BrowserStoreID.uuid(forWorkspaceID: Self.workspaceA.lowercased())
        #expect(lowercase == UUID(uuidString: "D1D34229-EEEB-B778-6776-E76FF20FDF64"))
        #expect(lowercase != UUID(uuidString: "EE33DB0A-F194-81CA-5FB7-5A72015C9471"))
    }

    @Test(arguments: ["", "not-a-ulid", "01J9ZQ3M6V8X0B2C4D5E6F7G8", "81J9ZQ3M6V8X0B2C4D5E6F7G8H", "01J9ZQ3M6V8X0B2C4D5E6F7G8Ｈ", "01J9ZQ3M6V8X0B2C4D5E6F7G8ſ"])
    func aWorkspaceIDThatIsNotAULIDIsRefused(_ workspaceID: String) {
        #expect(throws: BrowserStoreIDError.invalidWorkspaceID) { try BrowserStoreID.uuid(forWorkspaceID: workspaceID) }
    }

    @Test func twoWorkspacesGetDifferentStores() throws {
        #expect(try BrowserStoreID.uuid(forWorkspaceID: Self.workspaceA) != BrowserStoreID.uuid(forWorkspaceID: Self.workspaceB))
    }

    /// WebKit raises an exception (it would stop the app) for an all-zero identifier, so a digest that starts with 16 zero
    /// bytes is refused rather than handed over. No real input is known to hash to that.
    @Test func anAllZeroIdentifierIsRefused() throws {
        #expect(throws: BrowserStoreIDError.invalidWorkspaceID) { try BrowserStoreID.uuid(fromDigest: [UInt8](repeating: 0, count: 32)) }
        #expect(try BrowserStoreID.uuid(fromDigest: [UInt8](repeating: 0, count: 15) + [1] + [UInt8](repeating: 0, count: 16)) == UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
    }
}
