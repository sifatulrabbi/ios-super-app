import Foundation
import Testing
import ModuleKit
@testable import TerminalModule

struct TerminalBridgeTests {
    private struct NoSuchElement: Error, CustomStringConvertible { var description: String { "noSuchElement" } }
    private struct PageInput: Decodable { let url: String }

    private func call(_ capability: String = "browser.read-page.v1", _ input: String = "{}") -> TerminalCall {
        TerminalCall(id: "01ARZ3NDEKTSV4RRFFQ69G5FAV", capability: capability, input: Data(input.utf8))
    }

    private func error(_ answer: String) -> NSDictionary? { json(answer)?["error"] as? NSDictionary }

    @Test func theAgentsListIsTheSpecs() {
        #expect(TerminalBridge.agentCapabilities == [
            "browser.open-url.v1", "browser.list-tabs.v1", "browser.search.v1", "browser.navigate.v1", "browser.go-back.v1",
            "browser.read-page.v1", "browser.screenshot.v1", "browser.click.v1", "browser.type-text.v1", "notes.create-note.v1",
        ])
    }

    @Test(.timeLimit(.minutes(1))) func anAllowedCallGetsTheCapabilitysOutputUnderItsID() async {
        let bus = ScriptedBus { _, _ in Data(#"{"title":"a \"b\" é","tabID":"T1"}"#.utf8) }

        let answer = await TerminalBridge(capabilities: bus).answer(call("browser.read-page.v1", #"{"tabID":"T1"}"#))

        #expect(json(answer) == ["type": "result", "id": "01ARZ3NDEKTSV4RRFFQ69G5FAV", "output": ["title": "a \"b\" é", "tabID": "T1"]])
        #expect(bus.asked == ["browser.read-page.v1"])
        #expect(bus.inputs == [#"{"tabID":"T1"}"#])
    }

    @Test(.timeLimit(.minutes(1))) func anIDOffTheListIsRefusedAndNeverReachesTheBus() async {
        let bus = ScriptedBus { _, _ in Data("{}".utf8) }

        let answer = await TerminalBridge(capabilities: bus).answer(call("fixture.echo"))

        #expect(error(answer)?["code"] as? String == "not_allowed")
        #expect(json(answer)?["id"] as? String == "01ARZ3NDEKTSV4RRFFQ69G5FAV")
        #expect(bus.asked.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aMissingProviderIsUnavailable() async {
        #expect(error(await TerminalBridge(capabilities: ScriptedBus()).answer(call()))?["code"] as? String == "unavailable")
    }

    @Test(.timeLimit(.minutes(1))) func inputThatDoesNotDecodeIsInvalidAndSaysWhatIsMissing() async {
        let bus = ScriptedBus { _, input in
            _ = try JSONDecoder().decode(PageInput.self, from: input)
            return Data("{}".utf8)
        }

        let answer = error(await TerminalBridge(capabilities: bus).answer(call()))

        #expect(answer?["code"] as? String == "invalid_input")
        #expect(answer?["message"] as? String == #"missing "url""#)
    }

    @Test(.timeLimit(.minutes(1))) func anyOtherErrorIsFailedWithItsDescription() async {
        let bus = ScriptedBus { _, _ in throw NoSuchElement() }
        #expect(error(await TerminalBridge(capabilities: bus).answer(call())) == ["code": "failed", "message": "noSuchElement"])

        let closed = ScriptedBus { _, _ in throw CapabilityError.registrationClosed }
        #expect(error(await TerminalBridge(capabilities: closed).answer(call()))?["code"] as? String == "failed")
    }

    /// Sent as it is, the server would close the connection on it.
    @Test(.timeLimit(.minutes(1))) func anOutputOverTheFrameLimitIsFailedInstead() async {
        let bus = ScriptedBus { _, _ in Data("\"\(String(repeating: "a", count: 500))\"".utf8) }

        let answer = await TerminalBridge(capabilities: bus, maxAnswerBytes: 400).answer(call())

        #expect(error(answer)?["code"] as? String == "failed")
        #expect(answer.utf8.count <= 400)
    }
}

struct TerminalMessagesTests {
    @Test func theAppsMessagesHaveTheProtocolsShape() {
        #expect(json(TerminalMessages.hello(capabilities: ["a.b.v1"])) == ["type": "hello", "app": "iossuperapp", "capabilities": ["a.b.v1"]])
        #expect(json(TerminalMessages.resize(TerminalSize(cols: 80, rows: 24))) == ["type": "resize", "cols": 80, "rows": 24])
    }

    @Test func aCallKeepsItsInputAsJSON() throws {
        guard case .call(let call) = TerminalMessages.decode(#"{"type":"call","id":"X","capability":"browser.click.v1","input":{"ref":12,"submit":true}}"#) else {
            Issue.record("not a call")
            return
        }
        #expect(call.id == "X" && call.capability == "browser.click.v1")
        #expect(json(String(decoding: call.input, as: UTF8.self)) == ["ref": 12, "submit": true])
    }

    @Test func aCallWithoutInputAsksWithAnEmptyObject() {
        #expect(TerminalMessages.decode(#"{"type":"call","id":"X","capability":"browser.list-tabs.v1"}"#) == .call(TerminalCall(id: "X", capability: "browser.list-tabs.v1", input: Data("{}".utf8))))
    }

    @Test func exitAndUnknownFrames() {
        #expect(TerminalMessages.decode(#"{"type":"exit","code":130}"#) == .exit(code: 130))
        for text in [#"{"type":"later"}"#, #"{"type":"call","capability":"a.b"}"#, "[]", "nope", ""] {
            #expect(TerminalMessages.decode(text) == .unknown, "\(text)")
        }
    }
}
