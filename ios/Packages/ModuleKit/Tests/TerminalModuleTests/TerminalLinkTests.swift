import Foundation
import Synchronization
import Testing
import ModuleKit
@testable import TerminalModule

/// The connection's life with a scripted server.
@MainActor struct TerminalLinkTests {
    /// Waits only as long as the test wants, and records what was asked.
    private final class ManualSleep: Sendable {
        private let state = Mutex<(asked: [Duration], waiting: [CheckedContinuation<Void, Never>])>(([], []))
        var asked: [Duration] { state.withLock { $0.asked } }
        func callAsFunction(_ duration: Duration) async throws {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in state.withLock { $0.asked.append(duration); $0.waiting.append(continuation) } }
            } onCancel: { wake() }
            try Task.checkCancellation()
        }
        func wake() { for waiting in state.withLock({ state in defer { state.waiting = [] }; return state.waiting }) { waiting.resume() } }
    }

    private let display = FakeDisplay()
    private let sleep = ManualSleep()

    private func link(_ transport: FakeTransport, bus: any CapabilityBus = ScriptedBus()) -> TerminalLink {
        TerminalLink(transport: transport, bridge: TerminalBridge(capabilities: bus), display: display, sleep: { [sleep] in try await sleep($0) })
    }

    @Test(.timeLimit(.minutes(1))) func helloThenTheSizeGoOutFirst() async throws {
        let transport = FakeTransport()
        let link = link(transport)
        display.onResize?(TerminalSize(cols: 55, rows: 40))

        link.start(testEndpoint)
        #expect(link.status == .connecting)
        #expect(await eventually { link.status == .connected })

        let connection = try #require(transport.connections.first)
        #expect(transport.endpoints == [testEndpoint])
        #expect(connection.sent.count == 2)
        #expect(json(connection.sentTexts[0])?["capabilities"] as? [String] == TerminalBridge.agentCapabilities)
        #expect(json(connection.sentTexts[0])?["type"] as? String == "hello")
        #expect(json(connection.sentTexts[1]) == ["type": "resize", "cols": 55, "rows": 40])
    }

    @Test(.timeLimit(.minutes(1))) func aNewSizeIsSentOnceAndTypingAndOutputPassThrough() async throws {
        let transport = FakeTransport()
        let link = link(transport)
        link.start(testEndpoint)
        #expect(await eventually { link.status == .connected })
        let connection = try #require(transport.connections.first)

        display.onResize?(TerminalSize(cols: 80, rows: 24))
        display.onResize?(TerminalSize(cols: 80, rows: 24))
        display.onInput?(Data([0x1b, 0x5b, 0x41]))
        connection.push(.binary(Data("hi".utf8)))

        #expect(await eventually { display.output == Data("hi".utf8) })
        #expect(connection.sentTexts.count == 2, "hello and one resize")
        #expect(connection.sent.last == .binary(Data([0x1b, 0x5b, 0x41])))
    }

    @Test(.timeLimit(.minutes(1))) func aLongPasteGoesOutInFramesTheServerTakes() async throws {
        let transport = FakeTransport()
        let link = link(transport)
        link.start(testEndpoint)
        #expect(await eventually { link.status == .connected })
        let paste = Data(repeating: 0x61, count: TerminalMessages.maxBinaryFrameBytes + 5)

        display.onInput?(paste)

        let frames = try #require(transport.connections.first).sent.compactMap { if case .binary(let data) = $0 { data } else { nil } }
        #expect(frames.map(\.count) == [TerminalMessages.maxBinaryFrameBytes, 5])
        #expect(frames.reduce(Data(), +) == paste)
    }

    /// A slow call holds back neither a later one nor the shell's output.
    @Test(.timeLimit(.minutes(1))) func callsAreAnsweredSideBySide() async throws {
        let gate = ManualSleep()
        let bus = ScriptedBus { id, _ in
            if id.rawValue == "browser.navigate.v1" { try await gate(.zero) }
            return Data("{}".utf8)
        }
        let transport = FakeTransport()
        let link = link(transport, bus: bus)
        link.start(testEndpoint)
        #expect(await eventually { link.status == .connected })
        let connection = try #require(transport.connections.first)
        func answered() -> [String] { connection.sentTexts.compactMap(json).filter { $0["type"] as? String == "result" }.compactMap { $0["id"] as? String } }

        connection.push(.text(#"{"type":"call","id":"SLOW","capability":"browser.navigate.v1","input":{}}"#))
        connection.push(.text(#"{"type":"call","id":"FAST","capability":"browser.list-tabs.v1","input":{}}"#))

        #expect(await eventually { answered() == ["FAST"] })
        #expect(await eventually { !gate.asked.isEmpty })
        gate.wake()
        #expect(await eventually { answered() == ["FAST", "SLOW"] })
    }

    /// `-1e999` is JSON, but `JSONSerialization` reads it as infinity and can't write that back: writing raises an
    /// Objective-C exception, which `try?` doesn't catch and which ends the app.
    @Test(.timeLimit(.minutes(1)), arguments: ["-1e999", #"{"a":-1e999}"#, #"{"a":[{"b":-1e999}]}"#])
    func aNumberTooLargeToHoldIsRefusedAndTheConnectionGoesOn(_ input: String) async throws {
        let transport = FakeTransport()
        let link = link(transport, bus: ScriptedBus { _, _ in Data("{}".utf8) })
        link.start(testEndpoint)
        #expect(await eventually { link.status == .connected })
        let connection = try #require(transport.connections.first)
        func answer(_ id: String) -> NSDictionary? { connection.sentTexts.compactMap(json).first { $0["id"] as? String == id } }

        connection.push(.text(#"{"type":"call","id":"HUGE","capability":"no.such.v1","input":\#(input)}"#))
        connection.push(.text(#"{"type":"call","id":"NEXT","capability":"browser.list-tabs.v1","input":{}}"#))

        #expect(await eventually { answer("NEXT") != nil && answer("HUGE") != nil })
        #expect(answer("HUGE")?["error"] != nil)
        #expect(answer("NEXT")?["output"] != nil)
    }

    @Test(.timeLimit(.minutes(1))) func aDropIsRetriedWithGrowingWaitsAndAWorkingConnectionStartsThemOver() async throws {
        let transport = FakeTransport(failures: [.unreachable("no"), .refused(status: 502)])
        let link = link(transport)
        link.start(testEndpoint)

        #expect(await eventually { sleep.asked.count == 1 })
        #expect(link.status == .disconnected(.unreachable("no")))
        sleep.wake()
        #expect(await eventually { sleep.asked.count == 2 })
        sleep.wake()
        #expect(await eventually { link.status == .connected })
        #expect(sleep.asked == [.seconds(1), .seconds(2)])

        transport.connections[0].push(.binary(Data("$ ".utf8)))
        transport.connections[0].drop(.lost)
        #expect(await eventually { sleep.asked.count == 3 })
        #expect(link.status == .disconnected(.lost))
        #expect(sleep.asked.last == .seconds(1))
        sleep.wake()
        #expect(await eventually { transport.connections.count == 2 && link.status == .connected })
        #expect(json(transport.connections[1].sentTexts[0])?["type"] as? String == "hello", "Every connection says hello")
        #expect(display.resets == 2, "Every connection starts on a clean emulator")
    }

    @Test func theWaitsDoubleUpToHalfAMinute() {
        #expect((1...8).map { TerminalLink.retryDelay(afterFailures: $0) } == [1, 2, 4, 8, 16, 30, 30, 30].map { .seconds($0) })
    }

    @Test(.timeLimit(.minutes(1)), arguments: [TerminalDisconnect.unauthorized, .replaced])
    func aReasonThatNeedsTheUserIsNotRetriedUntilTheyAsk(_ reason: TerminalDisconnect) async {
        let transport = FakeTransport(failures: [reason])
        let link = link(transport)
        link.start(testEndpoint)
        #expect(await eventually { link.status == .disconnected(reason) })
        #expect(sleep.asked.isEmpty)

        link.reconnect()
        #expect(await eventually { link.status == .connected })
    }

    /// The server says `exit`, then closes normally.
    @Test(.timeLimit(.minutes(1))) func anEndedShellIsReportedAndNotStartedAgainByItself() async throws {
        let transport = FakeTransport()
        let link = link(transport)
        link.start(testEndpoint)
        #expect(await eventually { link.status == .connected })

        transport.connections[0].push(.text(#"{"type":"exit","code":0}"#))
        transport.connections[0].drop(.closedByServer)

        #expect(await eventually { link.status == .disconnected(.shellExited(code: 0)) })
        #expect(sleep.asked.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func comingBackToTheAppRetriesAtOnceOrChecksTheConnection() async throws {
        let transport = FakeTransport(failures: [.unreachable("no")])
        let link = link(transport)
        link.appReturned()
        #expect(link.status == .idle, "Nothing to do before a start")
        link.start(testEndpoint)
        #expect(await eventually { sleep.asked.count == 1 })

        link.appReturned()
        #expect(await eventually { link.status == .connected })
        #expect(sleep.asked.count == 1, "It didn't wait the retry out")

        link.appReturned()
        #expect(transport.connections[0].aliveChecks == 1)
        #expect(transport.connections.count == 1, "A live connection is kept")
    }

    @Test(.timeLimit(.minutes(1))) func stopClosesTheConnectionAndCancelsItsCalls() async throws {
        let gate = ManualSleep()
        let bus = ScriptedBus { _, _ in try await gate(.zero); return Data("{}".utf8) }
        let transport = FakeTransport()
        let link = link(transport, bus: bus)
        link.start(testEndpoint)
        #expect(await eventually { link.status == .connected })
        let connection = transport.connections[0]
        connection.push(.text(#"{"type":"call","id":"X","capability":"browser.navigate.v1","input":{}}"#))
        #expect(await eventually { gate.asked.count == 1 })
        let sent = connection.sent.count

        link.stop()
        link.stop()

        #expect(link.status == .idle)
        #expect(connection.isClosed)
        display.onInput?(Data([0x61]))
        for _ in 0..<50 { await Task.yield() }
        #expect(connection.sent.count == sent, "Neither the call's answer nor typing goes to an ended connection")
        #expect(link.status == .idle, "It doesn't come back")
        #expect(transport.connections.count == 1)
    }

    /// A host that accepts and then can't start its shell closes at once, every time.
    @Test(.timeLimit(.minutes(1))) func aServerThatEndsEveryConnectionAtOnceIsRetriedWithGrowingWaits() async {
        let transport = FakeTransport()
        let link = link(transport)
        link.start(testEndpoint)

        for attempt in 1...3 {
            #expect(await eventually { transport.connections.count == attempt && link.status == .connected })
            transport.connections[attempt - 1].drop(.lost)
            #expect(await eventually { sleep.asked.count == attempt })
            sleep.wake()
        }
        link.stop()

        #expect(sleep.asked == [.seconds(1), .seconds(2), .seconds(4)])
    }
}
