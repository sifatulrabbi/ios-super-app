import Foundation
import Observation

/// The form that asks for the server's address and the access token, on the Terminal's screen until both are saved and in
/// Settings > Terminal after. The saved token is never shown, only that there is one.
@MainActor @Observable final class TerminalSetupModel {
    static let placeholder = "ws://127.0.0.1:8436/v1/terminal"

    var serverURL = ""
    /// What the user is typing; emptied once it is saved.
    var token = ""
    private(set) var hasSavedToken = false
    private(set) var isSaving = false
    private(set) var problem: String?

    private let configuration: TerminalConfiguration
    /// Told after a save, so a running terminal connects with it.
    private let onSaved: @MainActor () async -> Void

    init(configuration: TerminalConfiguration, onSaved: @escaping @MainActor () async -> Void) {
        self.configuration = configuration
        self.onSaved = onSaved
    }

    /// Reads what is saved. For the settings screen, which builds a fresh model; the Terminal's screen calls `show` instead.
    func load() async {
        do {
            show(try await configuration.load())
        } catch {
            problem = "Could not read the Terminal's settings."
        }
    }

    func show(_ saved: TerminalConfiguration.Saved) {
        serverURL = saved.serverURL
        token = ""
        hasSavedToken = saved.token != nil
        problem = nil
    }

    func save() async {
        guard !isSaving else { return }
        guard let url = TerminalInput.serverURL(serverURL) else {
            problem = "Enter an address that starts with wss://, or with ws:// for a server on your own network."
            return
        }
        let typed = TerminalInput.token(token)
        guard typed != nil || token.isEmpty else {
            problem = "That isn't an access token: it has spaces or other characters a token can't have."
            return
        }
        isSaving = true
        defer { isSaving = false }
        do {
            if typed == nil {
                let saved = try await configuration.load()
                guard saved.tokenBelongs(to: url) else {
                    problem = saved.token == nil ? "Enter the access token." : "Enter the access token for this server. The saved one is for another."
                    return
                }
            }
            try await configuration.save(serverURL: url, token: typed)
            token = ""
            hasSavedToken = true
            problem = nil
        } catch {
            // Never the error itself: it says nothing the user can use.
            problem = "Could not save. Try again."
            return
        }
        await onSaved()
    }
}
