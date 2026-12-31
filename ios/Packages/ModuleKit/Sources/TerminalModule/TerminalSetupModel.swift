import Foundation
import Observation

/// The form that asks for the server's address and the access token, on the Terminal's screen until both are saved and in
/// Settings > Terminal after. The saved token is never shown, only that there is one.
@MainActor @Observable final class TerminalSetupModel {
    static let placeholder = "ws://127.0.0.1:8436/v1/terminal"

    var serverURL = ""
    /// What the user is typing; emptied once it is saved.
    var token = ""
    private(set) var isSaving = false
    private(set) var problem: String?

    /// The address last read or saved, to tell what was typed since.
    private var savedURL = ""
    private var savedToken: TerminalToken?

    private let configuration: TerminalConfiguration
    /// Told after a save, so a running terminal connects with it.
    private let onSaved: @MainActor () async -> Void

    init(configuration: TerminalConfiguration, onSaved: @escaping @MainActor () async -> Void) {
        self.configuration = configuration
        self.onSaved = onSaved
    }

    private var hasEdits: Bool { serverURL != savedURL || !token.isEmpty }

    /// Whether there is a saved token for the address in the field, which then needs none typed.
    var hasSavedToken: Bool {
        guard let savedToken, let url = TerminalInput.serverURL(serverURL) else { return false }
        return savedToken.belongs(to: url)
    }

    /// Reads what is saved, unless something typed isn't saved yet: a lock builds the settings screen again, and leaving to
    /// copy the token is what locks. For the settings screen; the Terminal's screen calls `show` instead.
    func load() async {
        guard !hasEdits else { return }
        do {
            let saved = try await configuration.load()
            guard !hasEdits else { return }
            show(saved)
        } catch {
            problem = "Could not read the Terminal's settings."
        }
    }

    func show(_ saved: TerminalConfiguration.Saved) {
        serverURL = saved.serverURL
        savedURL = saved.serverURL
        savedToken = saved.token
        token = ""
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
            let token = if let typed { TerminalToken(typed, for: url) } else { try await configuration.load().token }
            guard let token, token.belongs(to: url) else {
                problem = token == nil ? "Enter the access token." : "Enter the access token for this server. The saved one is for another."
                return
            }
            try await configuration.save(serverURL: url, token: typed)
            show(TerminalConfiguration.Saved(serverURL: url.absoluteString, token: token))
        } catch {
            // Never the error itself: it says nothing the user can use.
            problem = "Could not save. Try again."
            return
        }
        await onSaved()
    }
}
