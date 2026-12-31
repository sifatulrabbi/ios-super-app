import Foundation
import SwiftUI
import ModuleKit

/// A remote shell on a server the user runs, over one WebSocket, and the way an agent in that shell reaches the app: its
/// calls arrive on the same connection, and `TerminalBridge` passes the allowed ones to the modules that provide them.
///
/// Nothing is kept under the storage root. The server's address is a setting; the access token is in the Keychain, so the
/// entry carries `cleanupExternalData`. Without both, nothing connects. The connection belongs to the open session's
/// screen model: it starts when the Terminal's screen first shows, stays through locks and other modules' screens, and ends
/// with the session or the module. See AUTHORING.md.
public final class TerminalModule: ShellModule {
    public static let descriptor = ModuleDescriptor(
        // Permanent: it names the module's storage folder, its rows in the shell database, and its Keychain items.
        id: ModuleID("core.terminal"),
        displayName: "Terminal",
        systemImage: "terminal",
        releaseVersion: "1.0.0",
        storageSchemaVersion: 1,
        enabledByDefault: true
    )

    /// Removes the account's access token. A token that is already gone is success.
    public static let cleanupExternalData: @Sendable (AccountContext) async throws -> Void = { account in
        try KeychainTerminalTokenStore(workspaceID: account.workspaceID).delete()
    }

    let context: ModuleContext
    let configuration: TerminalConfiguration
    let screen: SessionScreenModel<TerminalScreenModel>
    /// The form in Settings > Terminal, once it was opened. See `makeSettingsView`.
    @MainActor private(set) var settingsForm: TerminalSetupModel?

    /// Builds nothing heavy and touches no files: the host builds one instance per start attempt.
    public convenience init(context: ModuleContext) {
        self.init(
            context: context,
            tokens: KeychainTerminalTokenStore(workspaceID: context.account.workspaceID),
            transport: URLSessionTerminalTransport(),
            makeDisplay: { SwiftTermDisplay() }
        )
    }

    /// `tokens`, `transport` and `makeDisplay` are for tests, which pass fakes.
    init(context: ModuleContext, tokens: any TerminalTokenStore, transport: any TerminalTransport, makeDisplay: @escaping @MainActor () -> any TerminalDisplay) {
        self.context = context
        let configuration = TerminalConfiguration(settings: context.settings, tokens: tokens)
        self.configuration = configuration
        let bridge = TerminalBridge(capabilities: context.capabilities)
        screen = SessionScreenModel(
            make: { _ in
                let display = makeDisplay()
                return TerminalScreenModel(configuration: configuration, link: TerminalLink(transport: transport, bridge: bridge, display: display), display: display)
            },
            willDrop: { $0.close() }
        )
    }

    /// Settings this build can't read (a newer build's) fail the start here, on Home, and are left as they were.
    public func start() async throws {
        _ = try await context.settings.value(TerminalSettings.self)
        context.logger.info("Terminal started")
    }

    /// Disconnects (the model's `willDrop`). Safe without a start, after a failed one, and when repeated.
    public func stop() async {
        await screen.drop()
        await MainActor.run { settingsForm = nil }
        context.logger.info("Terminal stopped")
    }

    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(TerminalScreenView(model: screen.model(for: session)))
    }
}

extension TerminalModule: ShellModuleLifecycle {
    /// iOS drops sockets while the app is away; the shell itself goes on in the server's tmux.
    public func appWillEnterForeground() async {
        await Self.appReturned(screen)
    }

    /// Closed in Recents: disconnect now.
    public func sessionDidClose(_ sessionID: String) async {
        await screen.close(sessionID: sessionID)
    }

    @MainActor private static func appReturned(_ screen: SessionScreenModel<TerminalScreenModel>) {
        screen.current?.link.appReturned()
    }
}

/// Settings > Terminal: the server and the token.
extension TerminalModule: ShellModuleSettingsUI {
    /// The same model each time, like `makeRootView`: this form has a Save button, so what is typed isn't saved yet when a lock
    /// builds the screen again. A save reaches the open terminal.
    @MainActor public func makeSettingsView() -> AnyView {
        let form = settingsForm ?? TerminalSetupModel(configuration: configuration) { [screen] in await screen.current?.configurationChanged() }
        settingsForm = form
        return AnyView(TerminalSettingsView(model: form))
    }
}
