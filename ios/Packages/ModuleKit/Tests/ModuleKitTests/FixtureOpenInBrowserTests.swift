import Foundation
import Synchronization
import Testing
import ModuleKit
@testable import ModuleHost
@testable import FixtureModule
import BrowserContracts

/// The Fixture's "Open in Browser" (ISA-57), the caller-side proof of OpenURL: it calls the contract through the shell's
/// router with the address typed in its field, with a stand-in Browser, and shows the new tab's ID or a short problem.
/// Showing the Browser is the Browser's own doing (BrowserOpenURLTests, and the app's UI test).
@MainActor struct FixtureOpenInBrowserTests {
    private let tabID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private func model(router: CapabilityRouter) throws -> FixtureViewModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let context = ModuleContext.forTests(id: FixtureModule.descriptor.id, root: root, router: router)
        return FixtureViewModel(counter: FixtureCounter(file: root.appendingPathComponent("counter.json")), context: context)
    }

    final class Inputs: Sendable {
        private let stored = Mutex<[OpenURL.Input]>([])
        var all: [OpenURL.Input] { stored.withLock { $0 } }
        func append(_ input: OpenURL.Input) { stored.withLock { $0.append(input) } }
    }

    /// Registers a stand-in Browser on `router` that records each input and answers with `answer`.
    @discardableResult
    private func provide(on router: CapabilityRouter, _ answer: @escaping @Sendable (OpenURL.Input) async throws -> OpenURL.Output) async throws -> Inputs {
        let inputs = Inputs()
        let bus = RunCapabilityBus(router: router, run: ModuleRun(moduleID: ModuleID("core.browser")))
        try await bus.register(OpenURL.self) { input in
            inputs.append(input)
            return try await answer(input)
        }
        return inputs
    }

    @Test(.timeLimit(.minutes(1))) func opensTheTypedAddressAndShowsTheTabID() async throws {
        let router = CapabilityRouter()
        let tabID = tabID
        let inputs = try await provide(on: router) { _ in OpenURL.Output(tabID: tabID) }
        let model = try model(router: router)
        model.note = "  http://127.0.0.1:8080/one \n"

        await model.openInBrowser()

        #expect(inputs.all == [OpenURL.Input(url: URL(string: "http://127.0.0.1:8080/one")!)])
        #expect(model.openedTabID == tabID)
        #expect(model.problem == nil)
    }

    @Test(.timeLimit(.minutes(1))) func saysTheBrowserIsntRunningWhenNothingProvidesOpenURL() async throws {
        let model = try model(router: CapabilityRouter())
        model.note = "https://example.com"

        await model.openInBrowser()

        #expect(model.openedTabID == nil)
        #expect(model.problem == "The Browser isn't running.")
    }

    /// The Fixture checks the input with the contract's own rules before calling, as AUTHORING asks of a caller.
    @Test(.timeLimit(.minutes(1)), arguments: ["", "not an address", "javascript:alert(1)", "example.com"])
    func anAddressTheBrowserWouldRefuseIsNotSent(_ typed: String) async throws {
        let router = CapabilityRouter()
        let tabID = tabID
        let inputs = try await provide(on: router) { _ in OpenURL.Output(tabID: tabID) }
        let model = try model(router: router)
        model.note = typed

        await model.openInBrowser()

        #expect(inputs.all.isEmpty)
        #expect(model.problem == "Type a web address (https://…) first.")
    }

    @Test(.timeLimit(.minutes(1))) func aFullBrowserSaysSo() async throws {
        let router = CapabilityRouter()
        try await provide(on: router) { _ in throw OpenURL.Failure.tabLimitReached }
        let model = try model(router: router)
        model.note = "https://example.com"

        await model.openInBrowser()

        #expect(model.problem == "The Browser has too many tabs.")
    }

    @Test(.timeLimit(.minutes(1))) func anyOtherErrorIsAPlainCouldNotOpen() async throws {
        let router = CapabilityRouter()
        try await provide(on: router) { _ in throw OpenURL.Failure.couldNotOpen }
        let model = try model(router: router)
        model.note = "https://example.com"

        await model.openInBrowser()

        #expect(model.openedTabID == nil)
        #expect(model.problem == "Could not open it in the Browser.")
    }

    /// A second tap while a call runs does nothing, so a double tap can't open two tabs.
    @Test(.timeLimit(.minutes(1))) func aSecondTapWhileOpeningOpensNoSecondTab() async throws {
        let router = CapabilityRouter()
        let gate = Gate()
        let tabID = tabID
        let inputs = try await provide(on: router) { _ in
            await gate.waitIgnoringCancellation()
            return OpenURL.Output(tabID: tabID)
        }
        let model = try model(router: router)
        model.note = "https://example.com"

        let first = Task { await model.openInBrowser() }
        await eventually { inputs.all.count == 1 && model.isOpeningInBrowser }
        await model.openInBrowser()
        gate.open()
        await first.value

        #expect(inputs.all.count == 1)
        #expect(!model.isOpeningInBrowser)
        #expect(model.openedTabID == tabID)
    }
}
