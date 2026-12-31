import Foundation
import Testing
@testable import TerminalModule

/// The real transport against a server on this Mac.
@MainActor struct URLSessionTerminalTransportTests {
    private let transport = URLSessionTerminalTransport()

    private func endpoint(_ server: LoopbackWebSocketServer) -> TerminalEndpoint { TerminalEndpoint(url: server.url, token: "test-token") }

    private func connect(to server: LoopbackWebSocketServer) async throws -> (any TerminalConnection, LoopbackWebSocketServer.Peer) {
        let connection = try await transport.connect(to: endpoint(server))
        #expect(await eventually { !server.peers.isEmpty })
        return (connection, try #require(server.peers.first))
    }

    // MARK: The handshake

    @Test(.timeLimit(.minutes(1))) func theHandshakeCarriesTheTokenAndTheProtocol() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }

        let connection = try await transport.connect(to: endpoint(server))
        defer { connection.close() }

        let request = try #require(server.requests.first)
        #expect(server.requests.count == 1)
        #expect(request.path == "/v1/terminal")
        #expect(request.headers["authorization"] == "Bearer test-token")
        #expect(request.headers["sec-websocket-protocol"] == "superapp.terminal.v1")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [(401, TerminalDisconnect.unauthorized), (404, .refused(status: 404)), (503, .refused(status: 503))])
    func aRefusedHandshakeSaysWhy(status: Int, reason: TerminalDisconnect) async throws {
        let server = try LoopbackWebSocketServer(.http(status: status))
        defer { server.stop() }

        await #expect(throws: reason) { try await transport.connect(to: endpoint(server)) }
    }

    @Test(.timeLimit(.minutes(1))) func nothingListeningIsUnreachable() async throws {
        let server = try LoopbackWebSocketServer()
        server.stop()

        let error = await #expect(throws: TerminalDisconnect.self) { try await transport.connect(to: endpoint(server)) }
        guard case .unreachable = error else { Issue.record("\(String(describing: error))"); return }
    }

    /// The token goes to the address the user typed and nowhere else.
    @Test(.timeLimit(.minutes(1)), arguments: [301, 302, 307, 308]) func aRedirectIsRefusedAndNeverFollowed(status: Int) async throws {
        let other = try LoopbackWebSocketServer()
        defer { other.stop() }
        let server = try LoopbackWebSocketServer(.http(status: status, headers: ["Location": "http://127.0.0.1:\(other.port)/v1/terminal"]))
        defer { server.stop() }

        await #expect(throws: TerminalDisconnect.refused(status: status)) { try await transport.connect(to: endpoint(server)) }
        #expect(server.requests.count == 1)
        #expect(other.requests.isEmpty)
    }

    /// Stopping the Terminal while a server says nothing must not wait for the handshake's 15 seconds.
    @Test(.timeLimit(.minutes(1))) func cancellingGivesUpOnASilentServerAtOnce() async throws {
        let server = try LoopbackWebSocketServer(.silence)
        defer { server.stop() }
        let connecting = Task { [transport, endpoint = endpoint(server)] in _ = try await transport.connect(to: endpoint) }
        #expect(await eventually { !server.requests.isEmpty })

        let cancelled = ContinuousClock.now
        connecting.cancel()

        await #expect(throws: TerminalDisconnect.self) { try await connecting.value }
        #expect(ContinuousClock.now - cancelled < .seconds(5))
    }

    // MARK: Open

    @Test(.timeLimit(.minutes(1))) func framesPassBothWaysInOrder() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }

        for number in 0..<20 { connection.send(.text("\(number)")) }
        connection.send(.binary(Data([0x1b, 0x5b, 0x41])))
        #expect(await eventually { !peer.binaries.isEmpty })
        #expect(peer.texts == (0..<20).map(String.init))
        #expect(peer.binaries == [Data([0x1b, 0x5b, 0x41])])

        // Longer than the 1 MB `URLSession` takes unless told otherwise.
        let long = String(repeating: "a", count: 3 * 1024 * 1024)
        peer.send(Data("out".utf8))
        peer.send(long)
        #expect(try await connection.receive() == .binary(Data("out".utf8)))
        #expect(try await connection.receive() == .text(long))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [(4000, TerminalDisconnect.replaced), (1000, .closedByServer), (1001, .closedByServer), (1011, .lost)])
    func theServersCloseSaysWhy(code: Int, reason: TerminalDisconnect) async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }

        peer.send(Data("last".utf8))
        peer.close(code: code)

        #expect(try await connection.receive() == .binary(Data("last".utf8)), "What came before the close is still read")
        await #expect(throws: reason) { try await connection.receive() }
    }

    @Test(.timeLimit(.minutes(1))) func aDroppedLineIsLost() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }

        peer.drop()

        await #expect(throws: TerminalDisconnect.lost) { try await connection.receive() }
    }

    @Test(.timeLimit(.minutes(1))) func closingTellsTheServerAndEndsTheWait() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        let waiting = Task { try await connection.receive() }

        connection.close()
        connection.close()

        await #expect(throws: TerminalDisconnect.self) { try await waiting.value }
        #expect(await eventually { peer.closeCode == 1000 })
    }

    // MARK: Signs of life. Each waits out the real limit, so they take several seconds.

    @Test(.timeLimit(.minutes(1))) func aServerThatStoppedAnsweringIsLost() async throws {
        let server = try LoopbackWebSocketServer(answersPings: false)
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }

        let asked = ContinuousClock.now
        connection.checkAlive()

        await #expect(throws: TerminalDisconnect.lost) { try await connection.receive() }
        #expect(ContinuousClock.now - asked < .seconds(20), "The app ended it, not the server's own stop at 30 seconds")
        #expect(peer.pings == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aQuietServerThatAnswersIsKept() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }

        connection.checkAlive()
        try await Task.sleep(for: .seconds(7))

        #expect(peer.pings == 1 && !peer.isOver)
    }

    /// A screenshot on its way out: the ping waits behind it, so its answer does too.
    @Test(.timeLimit(.minutes(1))) func aSlowUploadIsNotADeadConnection() async throws {
        let server = try LoopbackWebSocketServer(readsPerSecond: 300_000)
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }
        let screenshot = String(repeating: "a", count: 2_700_000)

        connection.send(.text(screenshot))
        connection.checkAlive()

        #expect(await eventually { !peer.texts.isEmpty || peer.isOver })
        #expect(peer.texts.map(\.count) == [screenshot.count])
    }

    /// The first screenshot arrived and the second is still on its way when the app asks.
    @Test(.timeLimit(.minutes(1))) func aSlowUploadAfterAnotherIsNotADeadConnection() async throws {
        let server = try LoopbackWebSocketServer(readsPerSecond: 300_000)
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }
        let screenshots = [600_000, 2_700_000]

        for length in screenshots { connection.send(.text(String(repeating: "a", count: length))) }
        #expect(await eventually { !peer.texts.isEmpty || peer.isOver })
        try await Task.sleep(for: .seconds(1))
        connection.checkAlive()

        #expect(await eventually { peer.texts.count == 2 || peer.isOver })
        #expect(peer.texts.map(\.count) == screenshots)
    }

    /// Screenshots that arrived long ago, whole or in small frames, say nothing about how long the next ping may take.
    @Test(.timeLimit(.minutes(1)), arguments: [1, 12, 1200]) func whatArrivedBeforeGivesADeadConnectionNoMoreTime(frames: Int) async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }
        // As the link does all along: `URLSession` reads the answers to its pings only while something waits for a frame.
        let receiving = Task { try await connection.receive() }
        for _ in 0..<frames { connection.send(.text(String(repeating: "a", count: 1_200_000 / frames))) }
        #expect(await eventually { peer.texts.count == frames })
        // Time for the server's answers to come back.
        try await Task.sleep(for: .seconds(1))

        peer.goSilent()
        let asked = ContinuousClock.now
        connection.checkAlive()

        await #expect(throws: TerminalDisconnect.lost) { try await receiving.value }
        #expect(ContinuousClock.now - asked < .seconds(12))
    }

    /// A long output on a slow network: the answer to the ping comes behind what the server already sent.
    @Test(.timeLimit(.minutes(1))) func aSlowDownloadIsNotADeadConnection() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }
        for _ in 0..<40 { peer.send(Data(repeating: 0x61, count: 10_000), after: 0.2) }
        peer.send("done")

        connection.checkAlive()

        var received = 0
        while case .binary(let bytes) = try await connection.receive() { received += bytes.count }
        #expect(received == 400_000)
    }

    /// A server busy sending a long output may give up on answering a ping. The output then ends, and the line is quiet but fine.
    @Test(.timeLimit(.minutes(1))) func aPingTheServerSkippedIsAskedAgain() async throws {
        let server = try LoopbackWebSocketServer()
        defer { server.stop() }
        let (connection, peer) = try await connect(to: server)
        defer { connection.close() }
        let receiving = Task { while true { _ = try await connection.receive() } }
        defer { receiving.cancel() }

        peer.goSilent()
        connection.checkAlive()
        #expect(await eventually { peer.pings == 1 })
        peer.answerAgain()
        peer.send(Data("the end of the output".utf8))
        // Past the first round, which the output keeps going, and the second, which needs an answer.
        try await Task.sleep(for: .seconds(13))

        #expect(!peer.isOver)
    }
}
