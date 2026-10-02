import Foundation
import Testing
@testable import iossuperapp

/// ISA-38: the bootstrap response may carry the server-confirmed email; the client only decodes it, never a token.
struct BootstrapResponseTests {
    @Test func decodesTheEmailWhenTheServerSendsIt() throws {
        let body = Data(#"{"data":{"account_id":"user_one","device_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","email":"one@example.com"},"meta":{"request_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV"}}"#.utf8)
        #expect(try HTTPBootstrapClient.identity(from: body) == BootstrapIdentity(accountID: "user_one", deviceID: "01ARZ3NDEKTSV4RRFFQ69G5FAV", email: "one@example.com"))
    }

    @Test func aMissingEmailDecodesAsNone() throws {
        let body = Data(#"{"data":{"account_id":"user_one","device_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV"},"meta":{"request_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV"}}"#.utf8)
        #expect(try HTTPBootstrapClient.identity(from: body).email == nil)
    }

    @Test func aBlankEmailDecodesAsNone() throws {
        let body = Data(#"{"data":{"account_id":"user_one","device_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","email":"  "},"meta":{"request_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV"}}"#.utf8)
        #expect(try HTTPBootstrapClient.identity(from: body).email == nil)
    }

    @Test func aNonStringEmailIsDroppedWithoutFailingTheBootstrap() throws {
        for value in ["42", "{\"a\":1}", "[\"x\"]", "true", "null"] {
            let prefix = #"{"data":{"account_id":"user_one","device_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV","email":"#
            let suffix = #"},"meta":{"request_id":"01ARZ3NDEKTSV4RRFFQ69G5FAV"}}"#
            let body = Data((prefix + value + suffix).utf8)
            let identity = try HTTPBootstrapClient.identity(from: body)
            #expect(identity.accountID == "user_one" && identity.email == nil, "email \(value)")
        }
    }

    @Test func anEmailLongerThan320CharactersIsTreatedAsMissing() {
        let longest = String(repeating: "a", count: 308) + "@example.com"
        #expect(longest.count == 320)
        #expect(AccountDisplay.normalizedEmail(longest) == longest)
        #expect(AccountDisplay.normalizedEmail("a" + longest) == nil)
        #expect(AccountDisplay.label(accountID: "user_9XYZ", email: "a" + longest) == "Account ending 9XYZ")
    }
}
