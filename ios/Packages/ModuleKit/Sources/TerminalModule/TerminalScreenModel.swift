import Foundation
import Observation

/// The Terminal's state for one session: the setup form or the terminal, and the connection. The module holds it (see
/// `SessionScreenModel`), so a lock, a visit to Home, and the Browser coming forward all leave the shell connected.
@MainActor @Observable final class TerminalScreenModel {
    enum Phase: Equatable {
        case loading
        /// Nothing saved yet, or the user is changing it.
        case setup
        case terminal
        /// The saved settings or the token couldn't be read. Nothing was changed.
        case unreadable
    }

    private(set) var phase = Phase.loading
    let link: TerminalLink
    let display: any TerminalDisplay
    private(set) var setup: TerminalSetupModel!

    private let configuration: TerminalConfiguration
    /// What was last read or saved, to put back in a form left without saving.
    private var saved: TerminalConfiguration.Saved?
    private var isClosed = false

    init(configuration: TerminalConfiguration, link: TerminalLink, display: any TerminalDisplay) {
        self.configuration = configuration
        self.link = link
        self.display = display
        setup = TerminalSetupModel(configuration: configuration) { [weak self] in await self?.configurationChanged() }
    }

    /// Reads what is saved and connects, the first time the screen shows. The screen is built again after every unlock and
    /// calls this again, which then does nothing.
    func appear() async {
        guard phase == .loading || phase == .unreadable else { return }
        await configurationChanged()
    }

    /// The address or the token was saved, here or in Settings: connect with them.
    func configurationChanged() async {
        do {
            let saved = try await configuration.load()
            guard !isClosed else { return }
            self.saved = saved
            setup.show(saved)
            if let endpoint = saved.endpoint {
                phase = .terminal
                link.start(endpoint)
            } else {
                phase = .setup
                link.stop()
            }
        } catch {
            guard !isClosed else { return }
            phase = .unreadable
            link.stop()
        }
    }

    /// Whether the form shows over a terminal that is set up, and so can be left without saving.
    var canLeaveSetup: Bool { phase == .setup && link.status != .idle }

    /// Shows the form with what is saved. The connection stays as it is until a save.
    func editConnection() {
        guard phase == .terminal else { return }
        phase = .setup
    }

    func leaveSetup() {
        guard canLeaveSetup else { return }
        if let saved { setup.show(saved) }
        phase = .terminal
    }

    func reconnect() { link.reconnect() }

    func toggleKeyboard() { display.toggleKeyboard() }

    /// Disconnects and lets the emulator go. The model shows nothing after.
    func close() {
        isClosed = true
        link.stop()
        display.close()
    }
}
