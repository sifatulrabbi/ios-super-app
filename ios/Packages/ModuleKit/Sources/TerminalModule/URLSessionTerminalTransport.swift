import Foundation
import Synchronization

/// The real transport. App Transport Security doesn't stop `URLSession` from opening `ws://` to any host (checked with the
/// app's Info.plist on iOS 27), so `TerminalInput.serverURL` is what keeps the token off unencrypted public connections.
struct URLSessionTerminalTransport: TerminalTransport {
    func connect(to endpoint: TerminalEndpoint) async throws -> any TerminalConnection {
        let connection = URLSessionTerminalConnection(endpoint: endpoint)
        try await connection.open()
        return connection
    }
}

/// One WebSocket. `URLSession` answers the server's pings by itself.
final class URLSessionTerminalConnection: NSObject, TerminalConnection, URLSessionWebSocketDelegate {
    /// For the handshake only: an open WebSocket may be silent for longer (checked: `timeoutIntervalForRequest` doesn't end one).
    private static let connectTimeout: TimeInterval = 15
    private static let aliveInterval: Duration = .seconds(30)
    private static let pongLimit: Duration = .seconds(5)
    /// A ping waits behind what was sent before it, a screenshot say, so it gets that long more: at the slowest upload
    /// still taken for a working one (bytes a second), and at most this many seconds.
    private static let slowestUpload = 32 * 1024, longestUpload = 120
    /// After this many bytes a ping of their own follows, so what arrived long ago gives a later ping no more time.
    private static let bytesPerPing = 64 * 1024
    /// `replaced`: another connection took this one's place.
    private static let replacedCloseCode = 4000

    /// `open()` waits for one of the delegate's two calls, which can come before it starts waiting.
    private enum Opening {
        case pending
        case waiting(CheckedContinuation<Void, any Error>)
        case settled(Result<Void, TerminalDisconnect>)
    }

    private let opening = Mutex(Opening.pending)
    private let keepAlive = Mutex<Task<Void, Never>?>(nil)
    /// Frames received, bytes sent, how many of those bytes had a ping sent after them, and how many had arrived at the last
    /// answered ping.
    private let traffic = Mutex<(received: Int, sent: Int, pinged: Int, arrived: Int)>((0, 0, 0, 0))
    private let request: URLRequest
    private let socket = Mutex<URLSessionWebSocketTask?>(nil)

    init(endpoint: TerminalEndpoint) {
        var request = URLRequest(url: endpoint.url)
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        request.setValue(TerminalMessages.subprotocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")
        self.request = request
    }

    private var task: URLSessionWebSocketTask? { socket.withLock { $0 } }

    func open() async throws {
        // Nothing of the connection is kept on disk, and no cookie of the app's goes with it.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.connectTimeout
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = TerminalMessages.maxTextFrameBytes
        socket.withLock { $0 = task }
        // The session holds its delegate (this) until its last task ends.
        session.finishTasksAndInvalidate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let settled: Result<Void, TerminalDisconnect>? = opening.withLock {
                    if case .settled(let result) = $0 { return result }
                    $0 = .waiting(continuation)
                    return nil
                }
                if let settled { continuation.resume(with: settled.mapError { $0 as any Error }) }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        let watch = Task { [weak self] in
            while (try? await Task.sleep(for: Self.aliveInterval)) != nil { await self?.endUnlessAlive() }
        }
        keepAlive.withLock { $0 = watch }
    }

    func receive() async throws -> TerminalFrame {
        guard let task else { throw TerminalDisconnect.lost }
        do {
            let message = try await task.receive()
            traffic.withLock { $0.received += 1 }
            switch message {
            case .data(let data): return .binary(data)
            case .string(let text): return .text(text)
            @unknown default: throw TerminalDisconnect.lost
            }
        } catch {
            switch task.closeCode {
            case _ where task.closeCode.rawValue == Self.replacedCloseCode: throw TerminalDisconnect.replaced
            case .normalClosure, .goingAway: throw TerminalDisconnect.closedByServer
            default: throw TerminalDisconnect.lost
            }
        }
    }

    func send(_ frame: TerminalFrame) {
        guard let task else { return }
        let (message, bytes): (URLSessionWebSocketTask.Message, Int) = switch frame {
        case .binary(let data): (.data(data), data.count)
        case .text(let text): (.string(text), text.utf8.count)
        }
        let sent: Int? = traffic.withLock {
            $0.sent += bytes
            guard $0.sent - $0.pinged >= Self.bytesPerPing else { return nil }
            $0.pinged = $0.sent
            return $0.sent
        }
        // `URLSession` sends in call order. A failed send ends the task, and `receive()` says why.
        task.send(message) { error in if error != nil { task.cancel() } }
        if let sent { ping(task, after: sent) }
    }

    /// Its answer says that the first `sent` bytes arrived.
    private func ping(_ task: URLSessionWebSocketTask, after sent: Int, onAnswer: @escaping @Sendable () -> Void = {}) {
        task.sendPing { [weak self] error in
            guard error == nil else { return }
            self?.traffic.withLock { $0.arrived = max($0.arrived, sent) }
            onAnswer()
        }
    }

    func checkAlive() {
        Task { [weak self] in await self?.endUnlessAlive() }
    }

    func close() {
        keepAlive.withLock { $0 }?.cancel()
        task?.cancel(with: .normalClosure, reason: nil)
    }

    /// A network that went away leaves a socket that looks open; only an unanswered ping tells. On a slow network the ping
    /// waits behind what the app is sending and its answer behind the shell's output, so neither counts as silence. Each round
    /// asks again: a server may leave a ping unanswered when it is busy sending.
    private func endUnlessAlive() async {
        guard let task else { return }
        let pong = PongFlag()
        while true {
            let asked = traffic.withLock { $0 }
            ping(task, after: asked.sent) { pong.set() }
            let upload = min((asked.sent - asked.arrived) / Self.slowestUpload, Self.longestUpload)
            try? await Task.sleep(for: Self.pongLimit + .seconds(upload))
            if Task.isCancelled || pong.isSet { return }
            guard traffic.withLock({ $0.received }) != asked.received else { return task.cancel() }
        }
    }

    private func settle(_ result: Result<Void, TerminalDisconnect>) {
        let waiting: CheckedContinuation<Void, any Error>? = opening.withLock {
            defer { if case .settled = $0 {} else { $0 = .settled(result) } }
            if case .waiting(let continuation) = $0 { return continuation }
            return nil
        }
        waiting?.resume(with: result.mapError { $0 as any Error })
    }

    // MARK: URLSession's delegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        settle(.success(()))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        settle(.failure(Self.reason(status: (task.response as? HTTPURLResponse)?.statusCode, error: error as? URLError)))
    }

    /// The token goes to the address the user typed and nowhere else.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    /// Why a handshake failed: the server's HTTP answer when there is one, else the system's error.
    static func reason(status: Int?, error: URLError?) -> TerminalDisconnect {
        if let status, status != 101 { return status == 401 ? .unauthorized : .refused(status: status) }
        return error.map { .unreachable($0.localizedDescription) } ?? .lost
    }
}

private final class PongFlag: Sendable {
    private let flag = Mutex(false)
    var isSet: Bool { flag.withLock { $0 } }
    func set() { flag.withLock { $0 = true } }
}
