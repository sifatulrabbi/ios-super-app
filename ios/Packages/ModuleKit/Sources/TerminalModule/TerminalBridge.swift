import Foundation
import ModuleKit

/// Answers the agent's calls: checks the capability against this list, calls it on the bus with the JSON it came with, and
/// turns whatever happens into the protocol's answer. It knows no contract: the module that provides a capability decodes
/// the input, checks it, and decides what to show.
struct TerminalBridge: Sendable {
    /// Everything the agent may call in this app; `hello` sends exactly this list, and any other ID is refused. Adding a
    /// capability here is what lets the agent use it, so add one only when it is safe for a program outside the app to call
    /// with nobody watching.
    static let agentCapabilities = [
        "browser.open-url.v1",
        "browser.list-tabs.v1",
        "browser.search.v1",
        "browser.navigate.v1",
        "browser.go-back.v1",
        "browser.read-page.v1",
        "browser.screenshot.v1",
        "browser.click.v1",
        "browser.type-text.v1",
        "notes.create-note.v1",
    ]

    let capabilities: any CapabilityBus
    var allowed = agentCapabilities
    var maxAnswerBytes = TerminalMessages.maxTextFrameBytes

    /// The answer to `call`, ready to send. Takes as long as the capability does; run each call in a task of its own.
    func answer(_ call: TerminalCall) async -> String {
        let answer = TerminalMessages.result(id: call.id, await perform(call))
        guard answer.utf8.count <= maxAnswerBytes else {
            // Sending it would make the server close the connection.
            return TerminalMessages.result(id: call.id, .failure(TerminalCallError(code: .failed, message: "the output is larger than \(maxAnswerBytes) bytes")))
        }
        return answer
    }

    private func perform(_ call: TerminalCall) async -> Result<Data, TerminalCallError> {
        guard allowed.contains(call.capability) else {
            return .failure(TerminalCallError(code: .notAllowed, message: "\(call.capability) is not one of this app's agent capabilities"))
        }
        do {
            return .success(try await capabilities.performJSON(CapabilityID(call.capability), input: call.input))
        } catch CapabilityError.unavailable(let id) {
            return .failure(TerminalCallError(code: .unavailable, message: "\(id) is not available right now"))
        } catch let error as DecodingError {
            return .failure(TerminalCallError(code: .invalidInput, message: Self.describe(error)))
        } catch {
            return .failure(TerminalCallError(code: .failed, message: String(describing: error)))
        }
    }

    /// What is wrong with the input and where, in a line the agent can act on.
    private static func describe(_ error: DecodingError) -> String {
        func at(_ path: [any CodingKey]) -> String { path.isEmpty ? "" : " at \(path.map(\.stringValue).joined(separator: "."))" }
        switch error {
        case .keyNotFound(let key, let context): return "missing \"\(key.stringValue)\"" + at(context.codingPath)
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context): return context.debugDescription + at(context.codingPath)
        @unknown default: return "the input could not be decoded"
        }
    }
}
