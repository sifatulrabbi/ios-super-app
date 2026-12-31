import Foundation
import Observation

/// The terminal's one connection: opens it, keeps it, and moves everything over it. Keyboard bytes and size changes go
/// out, the shell's output goes to the display, and each agent call is answered in a task of its own. It belongs to the
/// module's run, not to a view, so it stays up while the agent drives the Browser on screen.
///
/// A drop is retried with growing waits (`retryDelay`) for as long as retrying can help
/// (`TerminalDisconnect.retriesByItself`); `reconnect()` and the app's return try again at once, whatever the reason was.
@MainActor @Observable final class TerminalLink {
    enum Status: Equatable {
        /// Never started, or stopped.
        case idle
        case connecting
        case connected
        case disconnected(TerminalDisconnect)
    }

    private(set) var status = Status.idle

    private let transport: any TerminalTransport
    private let bridge: TerminalBridge
    private let display: any TerminalDisplay
    private let sleep: @Sendable (Duration) async throws -> Void

    private var endpoint: TerminalEndpoint?
    /// The grid's size once the view was laid out, sent on every connection.
    private var size: TerminalSize?
    private var connection: (any TerminalConnection)?
    /// Connects, receives, waits and connects again, until it is cancelled or a reason that needs the user ends it.
    private var run: Task<Void, Never>?
    /// Attempts in a row that brought nothing. Only a frame from the server ends the row: one that takes the connection and
    /// then can't start its shell would otherwise be asked again every second.
    private var failures = 0
    private var calls: [Int: Task<Void, Never>] = [:]
    private var nextCallKey = 0

    init(
        transport: any TerminalTransport,
        bridge: TerminalBridge,
        display: any TerminalDisplay,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.transport = transport
        self.bridge = bridge
        self.display = display
        self.sleep = sleep
        display.onInput = { [weak self] bytes in self?.sendInput(bytes) }
        display.onResize = { [weak self] size in self?.resize(to: size) }
    }

    /// 1, 2, 4, 8, 16, then 30 seconds.
    static func retryDelay(afterFailures failures: Int) -> Duration {
        .seconds(min(30, 1 << min(max(failures - 1, 0), 5)))
    }

    /// Connects to `endpoint`, in place of any connection there is.
    func start(_ endpoint: TerminalEndpoint) {
        stop()
        self.endpoint = endpoint
        failures = 0
        status = .connecting
        run = Task { [weak self] in await self?.keepConnected(to: endpoint) }
    }

    /// Ends the connection and every call in progress; nothing retries after. Safe to repeat.
    func stop() {
        run?.cancel()
        run = nil
        endCurrentConnection()
        endpoint = nil
        status = .idle
    }

    /// Tries again now. Does nothing before a start.
    func reconnect() {
        guard let endpoint else { return }
        start(endpoint)
    }

    /// The app came back: iOS drops sockets while it is away, without always saying so.
    func appReturned() {
        switch status {
        case .connected: connection?.checkAlive()
        case .disconnected: reconnect()
        case .connecting, .idle: break
        }
    }

    private func keepConnected(to endpoint: TerminalEndpoint) async {
        while !Task.isCancelled {
            status = .connecting
            let reason: TerminalDisconnect
            do {
                let connection = try await transport.connect(to: endpoint)
                guard !Task.isCancelled else { return connection.close() }
                reason = await use(connection)
            } catch {
                reason = error as? TerminalDisconnect ?? .lost
            }
            // A stop or a newer start already set the state; this run has nothing more to say.
            guard !Task.isCancelled else { return }
            endCurrentConnection()
            status = .disconnected(reason)
            guard reason.retriesByItself else { return }
            failures += 1
            guard (try? await sleep(Self.retryDelay(afterFailures: failures))) != nil else { return }
        }
    }

    /// Everything from connected to disconnected. Returns why it ended.
    private func use(_ connection: any TerminalConnection) async -> TerminalDisconnect {
        self.connection = connection
        display.reset()
        connection.send(.text(TerminalMessages.hello(capabilities: bridge.allowed)))
        if let size { connection.send(.text(TerminalMessages.resize(size))) }
        status = .connected
        var exitCode: Int?
        do {
            while true {
                let frame = try await connection.receive()
                guard !Task.isCancelled else { return .lost }
                failures = 0
                switch frame {
                case .binary(let bytes):
                    display.feed(bytes)
                case .text(let text):
                    switch TerminalMessages.decode(text) {
                    case .call(let call): answer(call, on: connection)
                    case .unreadableCall(let id):
                        connection.send(.text(TerminalMessages.result(id: id, .failure(TerminalCallError(code: .invalidInput, message: "the input has a number too large to read")))))
                    case .exit(let code): exitCode = code
                    case .unknown: break
                    }
                }
            }
        } catch {
            if let exitCode { return .shellExited(code: exitCode) }
            return error as? TerminalDisconnect ?? .lost
        }
    }

    /// Calls run side by side, so a slow page never holds back another call or the shell's output.
    private func answer(_ call: TerminalCall, on connection: any TerminalConnection) {
        let key = nextCallKey
        nextCallKey += 1
        calls[key] = Task { [weak self, bridge] in
            let answer = await bridge.answer(call)
            // The server already failed the calls of a connection that ended.
            guard !Task.isCancelled else { return }
            connection.send(.text(answer))
            self?.calls[key] = nil
        }
    }

    private func endCurrentConnection() {
        connection?.close()
        connection = nil
        for call in calls.values { call.cancel() }
        calls = [:]
    }

    /// Typing while there is no connection goes nowhere, like a real terminal's dead line.
    private func sendInput(_ bytes: Data) {
        guard let connection else { return }
        var rest = bytes[...]
        while !rest.isEmpty {
            connection.send(.binary(Data(rest.prefix(TerminalMessages.maxBinaryFrameBytes))))
            rest = rest.dropFirst(TerminalMessages.maxBinaryFrameBytes)
        }
    }

    private func resize(to size: TerminalSize) {
        guard size != self.size else { return }
        self.size = size
        connection?.send(.text(TerminalMessages.resize(size)))
    }
}
