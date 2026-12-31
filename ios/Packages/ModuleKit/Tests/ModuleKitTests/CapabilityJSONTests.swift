import Foundation
import Synchronization
import Testing
import ModuleKit
@testable import ModuleHost

/// A contract with everything the agent's JSON has: a URL, an optional field, and camelCase keys.
private enum OpenPage: ModuleAction {
    struct Input: Codable, Sendable, Equatable {
        let url: URL
        var maxTextLength: Int?
    }
    struct Output: Codable, Sendable, Equatable { let tabID: String }
    static let id = CapabilityID("test.open-page.v1")
}

/// `performJSON`: a capability called by its ID, with JSON in and out.
struct CapabilityJSONTests {
    let provider = ModuleID("dev.a"), caller = ModuleID("dev.b")

    private func bus(_ router: CapabilityRouter, _ id: ModuleID) -> RunCapabilityBus { RunCapabilityBus(router: router, run: ModuleRun(moduleID: id)) }

    @Test(.timeLimit(.minutes(1))) func decodesTheInputAndEncodesTheOutput() async throws {
        let router = CapabilityRouter()
        let received = Mutex<OpenPage.Input?>(nil)
        try await bus(router, provider).register(OpenPage.self) { input in
            received.withLock { $0 = input }
            return OpenPage.Output(tabID: "T1")
        }

        let output = try await bus(router, caller).performJSON(OpenPage.id, input: Data(#"{"url":"https://example.com/a"}"#.utf8))

        #expect(received.withLock { $0 } == OpenPage.Input(url: URL(string: "https://example.com/a")!, maxTextLength: nil))
        #expect(String(decoding: output, as: UTF8.self) == #"{"tabID":"T1"}"#)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["{}", #"{"url":7}"#, "not json", ""])
    func inputThatIsNotTheContractsIsADecodingErrorAndTheHandlerNeverRuns(_ input: String) async throws {
        let router = CapabilityRouter()
        try await bus(router, provider).register(OpenPage.self) { _ in
            Issue.record("the handler ran")
            return OpenPage.Output(tabID: "")
        }

        await #expect(throws: DecodingError.self) { try await bus(router, caller).performJSON(OpenPage.id, input: Data(input.utf8)) }
    }

    @Test(.timeLimit(.minutes(1))) func aHandlersErrorComesThroughUnchanged() async throws {
        struct Refused: Error, Equatable {}
        let router = CapabilityRouter()
        try await bus(router, provider).register(OpenPage.self) { _ in throw Refused() }

        await #expect(throws: Refused()) { try await bus(router, caller).performJSON(OpenPage.id, input: Data(#"{"url":"https://example.com"}"#.utf8)) }
    }

    @Test(.timeLimit(.minutes(1))) func anIDNobodyProvidesIsUnavailableAndSoIsOneWhoseRunClosed() async throws {
        let router = CapabilityRouter()
        let run = ModuleRun(moduleID: provider)
        await #expect(throws: CapabilityError.unavailable(OpenPage.id)) { try await bus(router, caller).performJSON(OpenPage.id, input: Data("{}".utf8)) }

        try await RunCapabilityBus(router: router, run: run).register(OpenPage.self) { _ in OpenPage.Output(tabID: "T1") }
        await router.close(run)
        await #expect(throws: CapabilityError.unavailable(OpenPage.id)) { try await bus(router, caller).performJSON(OpenPage.id, input: Data("{}".utf8)) }
    }

    /// A bus that only has the typed calls (another module's test fake) still conforms, and provides nothing by JSON.
    @Test(.timeLimit(.minutes(1))) func aBusWithoutAJSONPathAnswersUnavailable() async throws {
        struct TypedOnlyBus: CapabilityBus {
            func register<A: ModuleAction>(_ action: A.Type, handler: @escaping @Sendable (A.Input) async throws -> A.Output) async throws {}
            func perform<A: ModuleAction>(_ action: A.Type, input: A.Input) async throws -> A.Output { throw CapabilityError.unavailable(A.id) }
        }
        let bus: any CapabilityBus = TypedOnlyBus()
        await #expect(throws: CapabilityError.unavailable(OpenPage.id)) { try await bus.performJSON(OpenPage.id, input: Data("{}".utf8)) }
    }
}
