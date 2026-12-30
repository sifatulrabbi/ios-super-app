import Foundation

/// Where the terminal connects, and the secret it proves itself with.
struct TerminalEndpoint: Sendable, Equatable {
    let url: URL
    let token: String
}

enum TerminalFrame: Sendable, Equatable {
    /// Raw terminal bytes: the keyboard's to the server, the shell's from it.
    case binary(Data)
    /// One JSON message; see `TerminalMessages`.
    case text(String)
}

/// Opens connections to a terminal server. The real one is `URLSessionTerminalTransport`; tests script a fake.
protocol TerminalTransport: Sendable {
    /// Returns once the server accepted the connection. Throws a `TerminalDisconnect`, and gives up when its task is cancelled.
    func connect(to endpoint: TerminalEndpoint) async throws -> any TerminalConnection
}

protocol TerminalConnection: Sendable {
    /// The next frame. Throws a `TerminalDisconnect` once the connection has ended, whichever side ended it.
    func receive() async throws -> TerminalFrame
    /// Queues a frame, in call order. A send that fails ends the connection, so `receive()` reports it.
    func send(_ frame: TerminalFrame)
    /// Asks the server for a sign of life; without one the connection ends within a few seconds. For the return from the
    /// background, where a dead socket can look open for a long time.
    func checkAlive()
    /// Ends the connection. Safe to repeat.
    func close()
}

/// Why there is no connection. Holds no address and no token.
enum TerminalDisconnect: Error, Sendable, Equatable {
    /// The server refused the token.
    case unauthorized
    /// The server answered the upgrade with another HTTP status.
    case refused(status: Int)
    /// iOS blocks an unencrypted connection to a host name (App Transport Security).
    case insecureAddress
    /// No answer; the system's own words for why.
    case unreachable(String)
    /// The connection dropped.
    case lost
    /// The server closed it.
    case closedByServer
    /// Another device connected; the server keeps one connection at a time.
    case replaced
    /// The shell ended (`exit`).
    case shellExited(code: Int)

    /// Whether trying again on its own can help. A refused token needs the user; a device that replaced this one would be
    /// thrown off in turn, forever; a shell the user ended shouldn't start again by itself.
    var retriesByItself: Bool {
        switch self {
        case .refused, .unreachable, .lost, .closedByServer: true
        case .unauthorized, .insecureAddress, .replaced, .shellExited: false
        }
    }

    /// What the status line says after "Disconnected".
    var message: String {
        switch self {
        case .unauthorized: "The server refused the access token."
        case .refused(let status): "The server answered with HTTP \(status)."
        case .insecureAddress: "iOS blocks ws:// to this address. Use wss://."
        case .unreachable(let reason): reason
        case .lost: "The connection was lost."
        case .closedByServer: "The server closed the connection."
        case .replaced: "Another device took over the terminal."
        case .shellExited(let code): code == 0 ? "The shell ended." : "The shell ended with code \(code)."
        }
    }
}
