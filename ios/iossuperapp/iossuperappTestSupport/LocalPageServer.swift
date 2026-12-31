import Foundation
import Network

/// A tiny HTTP/1.1 server on 127.0.0.1 for the Browser's tests (ISA-74), shared by the hosted tests and the UI tests, so
/// neither needs the internet. The simulator's app and the test runner share the Mac's network, so a page served here
/// loads in the app's web view. Pages:
///
/// - `/one` and `/two`: titled "Page one" and "Page two", each linking to the other ("Go to page two", "Go to page one").
/// - `/form`: "Form", one text field `q` with a button, which opens `/one?q=<text>`.
/// - `/set-cookie?name=N&value=V`: sets the cookie `N=V` for a day and shows "Cookie set".
/// - `/show-cookie`: shows the `Cookie` header it received ("Cookie: N=V"), or "Cookie: none".
/// - `/slow`: "Slow page", its first half sent at once and the rest only after `slowDelay`, so the Browser shows its
///   progress line and Stop meanwhile.
/// - `/tall`: "Tall page", many lines ending in "End of page", with a fixed footer ("Fixed footer") at the bottom of the
///   viewport, for the page that runs behind the floating navigation bar.
/// - `/sound`: "Sound page", whose "Play sound" button loops a second of silence (ISA-90) and whose status line says
///   "Sound: playing" or "Sound: paused" as the page hears it. Silent, so a test run makes no noise, but to WebKit it is
///   sound like any other: an audio track, not muted.
///
/// Every response closes its connection. Plain http on loopback, so it shows the Browser loading pages, not App
/// Transport Security (which doesn't apply to loopback).
final class LocalPageServer: @unchecked Sendable {
    struct StartFailed: Error {}

    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalPageServer")

    /// Starts listening; `port` 0 picks a free one. A fixed port lets a test stop the server and start it again at the
    /// same address.
    init(port: UInt16 = 0) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let failed = LockedFlag(false)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed:
                failed.set(true)
                ready.signal()
            case .cancelled:
                failed.set(true)
                ready.signal()
                cancelled.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in Self.serve(connection, on: DispatchQueue(label: "LocalPageServer.connection")) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 10) == .success, !failed.get(), let bound = listener.port?.rawValue else {
            listener.cancel()
            throw StartFailed()
        }
        self.listener = listener
        self.port = bound
        self.cancelled = cancelled
    }

    private let cancelled: DispatchSemaphore
    private let stopped = LockedFlag(false)

    deinit { listener.cancel() }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    /// How long `/slow` waits before it answers.
    static let slowDelay: DispatchTimeInterval = .seconds(20)

    /// Stops listening and returns once the listener has let go of its port, so a server started next on the same port
    /// binds at once. Safe to repeat.
    func stop() {
        guard !stopped.get() else { return }
        stopped.set(true)
        listener.cancel()
        _ = cancelled.wait(timeout: .now() + 10)
    }

    private static func serve(_ connection: NWConnection, on queue: DispatchQueue) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private static func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                respond(to: head, on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receive(connection, buffer: buffer)
            }
        }
    }

    private static func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let target = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        let components = URLComponents(string: target)
        let path = components?.path ?? "/"
        let cookie = lines.dropFirst().first { $0.lowercased().hasPrefix("cookie:") }.map { String($0.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespaces) }
        var status = "200 OK"
        var extraHeaders: [String] = []
        var delay: DispatchTimeInterval?
        let body: String
        switch path {
        case "/slow":
            delay = slowDelay
            body = page("Slow page", link: nil) + String(repeating: "<!-- padding -->", count: 400)
        case "/tall":
            body = tallPage()
        case "/sound":
            body = soundPage()
        case "/one":
            body = page("Page one", link: ("/two", "Go to page two"))
        case "/two":
            body = page("Page two", link: ("/one", "Go to page one"))
        case "/form":
            body = page("Form", link: nil, content: "<form action=\"/one\"><input name=\"q\"><button>Search</button></form>")
        case "/set-cookie":
            let items = components?.queryItems ?? []
            let name = items.first { $0.name == "name" }?.value ?? "isa74"
            let value = items.first { $0.name == "value" }?.value ?? "set"
            extraHeaders.append("Set-Cookie: \(name)=\(value); Path=/; Max-Age=86400")
            body = page("Cookie set", link: nil)
        case "/show-cookie":
            body = page("Cookie: \(cookie ?? "none")", link: nil)
        default:
            status = "404 Not Found"
            body = page("Not found", link: nil)
        }
        let bytes = Data(body.utf8)
        let response = (["HTTP/1.1 \(status)", "Content-Type: text/html; charset=utf-8", "Content-Length: \(bytes.count)", "Cache-Control: no-store", "Connection: close"] + extraHeaders)
            .joined(separator: "\r\n") + "\r\n\r\n"
        guard let delay, let queue = connection.queue else {
            connection.send(content: Data(response.utf8) + bytes, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        // The head and the first part now, so the page starts showing (WebKit's Stop has no effect on a load still
        // waiting for its first byte); the rest after `delay`.
        let split = bytes.count / 2
        connection.send(content: Data(response.utf8) + bytes.prefix(split), completion: .contentProcessed { _ in })
        queue.asyncAfter(deadline: .now() + delay) {
            connection.send(content: bytes.dropFirst(split), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private static func tallPage() -> String {
        let lines = (1...120).map { "<p>Line \($0)</p>" }.joined()
        let footer = "<div style=\"position:fixed;left:0;right:0;bottom:0;height:32px;background:#ddd\">Fixed footer</div>"
        return "<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width\"><title>Tall page</title></head><body><h1>Tall page</h1>\(lines)<p>End of page</p>\(footer)</body></html>"
    }

    /// The sound is made in the page (a WAV of 8 kHz, 16-bit mono zeros, as a blob), so the server needs no media file
    /// and no range requests.
    private static func soundPage() -> String {
        let script = """
        function silence() {
          const rate = 8000, bytes = rate * 2, buffer = new ArrayBuffer(44 + bytes), view = new DataView(buffer);
          const text = (at, s) => { for (let i = 0; i < s.length; i++) view.setUint8(at + i, s.charCodeAt(i)); };
          text(0, 'RIFF'); view.setUint32(4, 36 + bytes, true); text(8, 'WAVE'); text(12, 'fmt ');
          view.setUint32(16, 16, true); view.setUint16(20, 1, true); view.setUint16(22, 1, true);
          view.setUint32(24, rate, true); view.setUint32(28, rate * 2, true); view.setUint16(32, 2, true);
          view.setUint16(34, 16, true); text(36, 'data'); view.setUint32(40, bytes, true);
          return new Blob([buffer], { type: 'audio/wav' });
        }
        const audio = new Audio(URL.createObjectURL(silence()));
        audio.loop = true;
        const status = document.getElementById('status');
        audio.addEventListener('playing', () => { status.textContent = 'Sound: playing'; });
        audio.addEventListener('pause', () => { status.textContent = 'Sound: paused'; });
        document.getElementById('play').addEventListener('click', () => audio.play());
        """
        return "<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width\"><title>Sound page</title></head><body><h1>Sound page</h1><button id=\"play\">Play sound</button><p id=\"status\">Sound: not started</p><script>\(script)</script></body></html>"
    }

    private static func page(_ title: String, link: (href: String, text: String)?, content: String = "") -> String {
        let anchor = link.map { "<p><a href=\"\($0.href)\">\($0.text)</a></p>" } ?? ""
        return "<!doctype html><html><head><meta name=\"viewport\" content=\"width=device-width\"><title>\(title)</title></head><body><h1>\(title)</h1>\(anchor)\(content)</body></html>"
    }
}

/// A flag set on the listener's queue and read on the test's.
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) { self.value = value }
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    func get() -> Bool { lock.withLock { value } }
}
