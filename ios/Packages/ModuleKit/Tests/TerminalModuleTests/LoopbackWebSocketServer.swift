import CryptoKit
import Foundation
import Synchronization

/// A WebSocket server on 127.0.0.1 for the real transport's tests. It is plain sockets, so a test can also be the kind of
/// server no library lets you be: one that never answers, drops the line, or is slow. It takes one connection per upgrade
/// and keeps each one's story in a `Peer`.
final class LoopbackWebSocketServer: Sendable {
    struct Request: Sendable {
        /// The path as asked for, query included.
        let path: String
        /// Names in lowercase.
        let headers: [String: String]
    }

    enum Answer: Sendable {
        case accept
        /// An ordinary HTTP answer in place of the upgrade.
        case http(status: Int, headers: [String: String] = [:])
        /// The line stays open and nothing is ever said.
        case silence
    }

    let port: UInt16
    private let listener: Int32
    private let answer: Answer
    private let answersPings: Bool
    private let readsPerSecond: Int?
    private let state = Mutex<(requests: [Request], peers: [Peer], sockets: [Int32], stopped: Bool)>(([], [], [], false))

    /// `readsPerSecond` is how many bytes a second it takes in, for a slow upload; nil is as fast as they come.
    init(_ answer: Answer = .accept, answersPings: Bool = true, readsPerSecond: Int? = nil) throws {
        self.answer = answer
        self.answersPings = answersPings
        self.readsPerSecond = readsPerSecond
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        // Small, so what a slow reader hasn't taken waits at the sender instead of here. Accepted sockets inherit it.
        var buffer: Int32 = 64 * 1024
        if readsPerSecond != nil { setsockopt(listener, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size)) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &length) == 0 }
        }
        guard bound else { let code = errno; Darwin.close(listener); throw POSIXError(.init(rawValue: code) ?? .EIO) }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in acceptAll() }
        // A test that waits for a connection's end can't be cancelled out of it, so a regression would hang the whole run.
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [weak self] in self?.stop() }
    }

    var url: URL { URL(string: "ws://127.0.0.1:\(port)/v1/terminal")! }
    var requests: [Request] { state.withLock { $0.requests } }
    /// The accepted WebSockets, oldest first.
    var peers: [Peer] { state.withLock { $0.peers } }

    /// Ends everything; safe to repeat. Call it in a `defer`: the threads hold the server until then. After 30 seconds it
    /// happens by itself.
    func stop() {
        state.withLock { state in
            guard !state.stopped else { return }
            state.stopped = true
            // In the lock: `serve` closes a socket only after taking it off this list, so none here is a reused number.
            for socket in state.sockets { shutdown(socket, SHUT_RDWR) }
            Darwin.close(listener)
        }
    }

    private func acceptAll() {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let stopped = state.withLock { state in
                if !state.stopped { state.sockets.append(client) }
                return state.stopped
            }
            if stopped { Darwin.close(client); return }
            Thread.detachNewThread { [self] in serve(client) }
        }
    }

    private func serve(_ client: Int32) {
        let reader = SocketReader(socket: client, bytesPerSecond: readsPerSecond)
        defer {
            state.withLock { $0.sockets.removeAll { $0 == client } }
            Darwin.close(client)
        }
        guard let head = reader.head() else { return }
        let lines = head.components(separatedBy: "\r\n")
        let headers = Dictionary(lines.dropFirst().compactMap { line in
            line.firstIndex(of: ":").map { (line[..<$0].lowercased(), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
        }, uniquingKeysWith: { first, _ in first })
        state.withLock { $0.requests.append(Request(path: lines[0].components(separatedBy: " ").dropFirst().first ?? "", headers: headers)) }
        switch answer {
        case .silence:
            while reader.next() != nil {}
        case .http(let status, let extra):
            let fields = extra.map { "\($0.key): \($0.value)\r\n" }.joined()
            Peer.writeAll(Data("HTTP/1.1 \(status) Test\r\n\(fields)Content-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: client)
        case .accept:
            let digest = Insecure.SHA1.hash(data: Data(((headers["sec-websocket-key"] ?? "") + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let subprotocol = headers["sec-websocket-protocol"].map { "Sec-WebSocket-Protocol: \($0)\r\n" } ?? ""
            let peer = Peer(socket: client)
            Peer.writeAll(Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\(subprotocol)Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n".utf8), to: client)
            state.withLock { $0.peers.append(peer) }
            peer.receiveAll(from: reader, answersPings: answersPings)
        }
    }

    /// The server's end of one WebSocket.
    final class Peer: Sendable {
        private struct State {
            var texts: [String] = []
            var binaries: [Data] = []
            var pings = 0
            var isSilent = false
            var closeCode: Int?
            var isOver = false
        }

        private let socket: Int32
        private let state = Mutex(State())
        /// Everything it sends goes out here, one after the other, so a pong waits behind the frames before it.
        private let output = DispatchQueue(label: "loopback.output")

        fileprivate init(socket: Int32) { self.socket = socket }

        var texts: [String] { state.withLock { $0.texts } }
        var binaries: [Data] { state.withLock { $0.binaries } }
        var pings: Int { state.withLock { $0.pings } }
        /// The code of the app's close frame.
        var closeCode: Int? { state.withLock { $0.closeCode } }
        /// The app's side of the line is gone.
        var isOver: Bool { state.withLock { $0.isOver } }

        func send(_ text: String) { send(opcode: 0x1, Data(text.utf8)) }
        /// `after` is how long this frame takes to go out, for a slow download.
        func send(_ bytes: Data, after delay: TimeInterval = 0) { send(opcode: 0x2, bytes, after: delay) }
        func close(code: Int) { send(opcode: 0x8, Data([UInt8(code >> 8), UInt8(code & 0xFF)])) }
        /// From here on it still reads, but answers no more pings: to the app, a network that went away.
        func goSilent() { state.withLock { $0.isSilent = true } }
        func answerAgain() { state.withLock { $0.isSilent = false } }
        /// Drops the line without a word.
        func drop() { output.async { [socket] in _ = shutdown(socket, SHUT_RDWR) } }

        private func send(opcode: UInt8, _ payload: Data, after delay: TimeInterval = 0) {
            var frame = Data([0x80 | opcode])
            switch payload.count {
            case ..<126: frame.append(UInt8(payload.count))
            case ...0xFFFF: frame.append(contentsOf: [126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
            default: frame.append(127); frame.append(contentsOf: (0..<8).reversed().map { UInt8(truncatingIfNeeded: payload.count >> ($0 * 8)) })
            }
            frame.append(payload)
            output.async { [socket, frame] in
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                Self.writeAll(frame, to: socket)
            }
        }

        fileprivate func receiveAll(from reader: SocketReader, answersPings: Bool) {
            var message = Data(), kind: UInt8 = 0
            while let first = reader.next(), let second = reader.next() {
                var length = Int(second & 0x7F)
                if length >= 126 {
                    guard let extended = reader.next(count: length == 126 ? 2 : 8) else { break }
                    length = extended.reduce(0) { $0 << 8 | Int($1) }
                }
                guard let mask = reader.next(count: 4), var payload = reader.next(count: length) else { break }
                payload.withUnsafeMutableBytes { bytes in for index in bytes.indices { bytes[index] ^= mask[index & 3] } }
                switch first & 0x0F {
                case 0x8:
                    state.withLock { $0.closeCode = payload.count >= 2 ? Int(payload[0]) << 8 | Int(payload[1]) : 1005 }
                case 0x9:
                    let isSilent = state.withLock { $0.pings += 1; return $0.isSilent }
                    if answersPings, !isSilent { send(opcode: 0xA, payload) }
                case 0xA:
                    break
                case let opcode:
                    if opcode != 0 { kind = opcode; message = Data() }
                    message.append(payload)
                    guard first & 0x80 != 0 else { continue }
                    state.withLock { [message, kind] in if kind == 0x1 { $0.texts.append(String(decoding: message, as: UTF8.self)) } else { $0.binaries.append(message) } }
                }
            }
            state.withLock { $0.isOver = true }
            // The socket is closed by the caller next; nothing may be writing to it then.
            shutdown(socket, SHUT_RDWR)
            output.sync {}
        }

        fileprivate static func writeAll(_ data: Data, to socket: Int32) {
            data.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = write(socket, bytes.baseAddress! + sent, bytes.count - sent)
                    guard count > 0 else { return }
                    sent += count
                }
            }
        }
    }
}

/// Blocking reads from one socket, at most `bytesPerSecond`. Used by one thread.
private final class SocketReader {
    private let socket: Int32
    private let bytesPerSecond: Int?
    private var chunk = [UInt8](repeating: 0, count: 16 * 1024)
    private var index = 0, end = 0

    init(socket: Int32, bytesPerSecond: Int?) {
        self.socket = socket
        self.bytesPerSecond = bytesPerSecond
    }

    private func fill() -> Bool {
        let count = read(socket, &chunk, chunk.count)
        guard count > 0 else { return false }
        if let bytesPerSecond { Thread.sleep(forTimeInterval: Double(count) / Double(bytesPerSecond)) }
        (index, end) = (0, count)
        return true
    }

    func next() -> UInt8? {
        guard index < end || fill() else { return nil }
        defer { index += 1 }
        return chunk[index]
    }

    func next(count: Int) -> Data? {
        var data = Data(capacity: count)
        while data.count < count {
            guard index < end || fill() else { return nil }
            let taken = min(count - data.count, end - index)
            data.append(contentsOf: chunk[index..<index + taken])
            index += taken
        }
        return data
    }

    /// The HTTP request, without the empty line that ends it.
    func head() -> String? {
        var head = Data()
        while !head.suffix(4).elementsEqual(Data("\r\n\r\n".utf8)) {
            guard let byte = next() else { return nil }
            head.append(byte)
        }
        return String(decoding: head.dropLast(4), as: UTF8.self)
    }
}
