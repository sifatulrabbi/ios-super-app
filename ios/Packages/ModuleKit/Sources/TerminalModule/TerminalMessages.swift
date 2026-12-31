import Foundation

/// The terminal's grid, in character cells.
struct TerminalSize: Sendable, Equatable {
    let cols: Int
    let rows: Int
}

/// One call from the agent, sent by the server for the app to answer.
struct TerminalCall: Sendable, Equatable {
    /// The server's ULID for this call; the answer carries it back.
    let id: String
    let capability: String
    /// The contract's input, as JSON. The bridge passes it on without looking inside.
    let input: Data
}

/// Why a call failed, in the protocol's codes.
struct TerminalCallError: Error, Sendable, Equatable {
    enum Code: String, Sendable {
        /// The capability isn't on the app's list.
        case notAllowed = "not_allowed"
        /// Nothing provides it, or its module can't do it now.
        case unavailable
        /// The input isn't the contract's.
        case invalidInput = "invalid_input"
        /// The handler threw.
        case failed
    }

    let code: Code
    let message: String
}

/// The text frames of the `superapp.terminal.v1` WebSocket protocol, one JSON object each with a `type`. The terminal's own
/// bytes travel in binary frames and never pass here.
enum TerminalMessages {
    static let subprotocol = "superapp.terminal.v1"
    /// The server refuses a longer text frame and closes the connection.
    static let maxTextFrameBytes = 32 * 1024 * 1024
    /// The server refuses a longer binary frame.
    static let maxBinaryFrameBytes = 1024 * 1024

    enum FromServer: Sendable, Equatable {
        case call(TerminalCall)
        /// A call whose input can't be passed on; it is answered `invalid_input`.
        case unreadableCall(id: String)
        /// The shell ended; the server closes the connection next.
        case exit(code: Int)
        /// An unknown type, or a frame that isn't the protocol's: ignored, so a newer server can add types.
        case unknown
    }

    static func decode(_ text: String) -> FromServer {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], let type = object["type"] as? String else { return .unknown }
        switch type {
        case "call":
            // Without an ID there is nothing to answer.
            guard let id = object["id"] as? String, let capability = object["capability"] as? String else { return .unknown }
            let value = object["input"] ?? [String: Any]()
            // `-1e999` is read as infinity, and writing that back raises an Objective-C exception, which `try?` doesn't catch
            // and which would end the app. So ask first.
            guard JSONSerialization.isValidJSONObject([value]), let input = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
            else { return .unreadableCall(id: id) }
            return .call(TerminalCall(id: id, capability: capability, input: input))
        case "exit":
            return .exit(code: object["code"] as? Int ?? 0)
        default:
            return .unknown
        }
    }

    /// Sent once, first, on every connection: what the agent may call in this app.
    static func hello(capabilities: [String]) -> String {
        struct Hello: Encodable { let type = "hello", app = "iossuperapp"; let capabilities: [String] }
        return encode(Hello(capabilities: capabilities))
    }

    static func resize(_ size: TerminalSize) -> String {
        struct Resize: Encodable { let type = "resize"; let cols, rows: Int }
        return encode(Resize(cols: size.cols, rows: size.rows))
    }

    /// The answer to a call. The output is already JSON (a screenshot's can be many megabytes), so it is put in as it is
    /// rather than decoded and encoded again.
    static func result(id: String, _ result: Result<Data, TerminalCallError>) -> String {
        switch result {
        case .success(let output):
            return #"{"type":"result","id":\#(encode(id)),"output":\#(String(decoding: output, as: UTF8.self))}"#
        case .failure(let error):
            struct Failure: Encodable {
                struct Details: Encodable { let code, message: String }
                let type = "result"
                let id: String
                let error: Details
            }
            return encode(Failure(id: id, error: .init(code: error.code.rawValue, message: error.message)))
        }
    }

    private static func encode(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Strings and integers only, which always encode.
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
