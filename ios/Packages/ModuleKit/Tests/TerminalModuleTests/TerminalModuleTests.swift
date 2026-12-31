import Foundation
import Testing
import ModuleKit
import ModuleHost
@testable import TerminalModule

@MainActor struct TerminalModuleTests {
    private let session = ModuleSession(id: "session-1")

    /// A module with a saved address and token, unless `configured` is false.
    private func module(configured: Bool = true, tokens: MemoryTokenStore? = nil, transport: FakeTransport = FakeTransport(), display: FakeDisplay = FakeDisplay()) async throws -> TerminalModule {
        let module = TerminalModule(context: testContext(), tokens: tokens ?? MemoryTokenStore(configured ? testToken : nil), transport: transport, makeDisplay: { display })
        if configured { try await module.configuration.save(serverURL: testEndpoint.url, token: nil) }
        return module
    }

    @Test func theDescriptorPassesTheRegistry() throws {
        let entry = ModuleEntry(descriptor: TerminalModule.descriptor, storageMigration: nil, cleanupExternalData: TerminalModule.cleanupExternalData) { TerminalModule(context: $0) }
        #expect(try ModuleRegistry([entry]).descriptors.map(\.id) == [ModuleID("core.terminal")])
    }

    @Test(.timeLimit(.minutes(1))) func withNothingSavedTheScreenAsksAndNothingConnects() async throws {
        let transport = FakeTransport()
        let model = try await module(configured: false, transport: transport).screen.model(for: session)

        await model.appear()

        #expect(model.phase == .setup)
        #expect(!model.canLeaveSetup)
        #expect(transport.endpoints.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func savingTheFormConnectsWithIt() async throws {
        let transport = FakeTransport()
        let model = try await module(configured: false, transport: transport).screen.model(for: session)
        await model.appear()
        model.setup.serverURL = testEndpoint.url.absoluteString
        model.setup.token = testEndpoint.token

        await model.setup.save()

        #expect(model.phase == .terminal)
        #expect(await eventually { model.link.status == .connected })
        #expect(transport.endpoints == [testEndpoint])
    }

    /// A lock builds the screen again, and the Browser coming forward takes it away: the connection stays through both.
    @Test(.timeLimit(.minutes(1))) func theFirstShowConnectsAndLaterOnesKeepTheConnection() async throws {
        let transport = FakeTransport()
        let module = try await module(transport: transport)
        let model = module.screen.model(for: session)
        await model.appear()
        #expect(await eventually { model.link.status == .connected })

        await module.screen.model(for: session).appear()

        #expect(module.screen.model(for: session) === model)
        #expect(transport.connections.count == 1 && !transport.connections[0].isClosed)
    }

    @Test(.timeLimit(.minutes(1))) func changingTheConnectionCanBeLeftWithoutTouchingIt() async throws {
        let transport = FakeTransport()
        let model = try await module(transport: transport).screen.model(for: session)
        await model.appear()
        #expect(await eventually { model.link.status == .connected })

        model.editConnection()
        #expect(model.phase == .setup && model.canLeaveSetup)
        #expect(model.setup.serverURL == testEndpoint.url.absoluteString)
        model.setup.serverURL = "wss://typed.but.not.saved"
        model.setup.token = "typed"
        model.leaveSetup()

        #expect(model.phase == .terminal && model.link.status == .connected)
        #expect(transport.connections.count == 1)
        #expect(model.setup.serverURL == testEndpoint.url.absoluteString && model.setup.token.isEmpty, "The form forgets what wasn't saved")
    }

    @Test(.timeLimit(.minutes(1))) func aSaveInSettingsReconnectsTheOpenTerminal() async throws {
        let transport = FakeTransport()
        let module = try await module(transport: transport)
        let model = module.screen.model(for: session)
        await model.appear()
        #expect(await eventually { model.link.status == .connected })

        try await module.configuration.save(serverURL: URL(string: "wss://other.example/v1/terminal")!, token: "next")
        await model.configurationChanged()

        #expect(await eventually { transport.connections.count == 2 && model.link.status == .connected })
        #expect(transport.connections[0].isClosed)
        #expect(transport.endpoints.last == TerminalEndpoint(url: URL(string: "wss://other.example/v1/terminal")!, token: "next"))
    }

    @Test(.timeLimit(.minutes(1))) func anUnreadableTokenIsSaidAndCanBeTriedAgain() async throws {
        let tokens = MemoryTokenStore(testToken)
        let model = try await module(tokens: tokens).screen.model(for: session)
        tokens.setFails(true)
        await model.appear()
        #expect(model.phase == .unreadable)

        tokens.setFails(false)
        await model.appear()
        #expect(model.phase == .terminal)
    }

    @Test(.timeLimit(.minutes(1))) func closingTheSessionDisconnectsAndAnotherIDDoesNot() async throws {
        let transport = FakeTransport(), display = FakeDisplay()
        let module = try await module(transport: transport, display: display)
        let model = module.screen.model(for: session)
        await model.appear()
        #expect(await eventually { model.link.status == .connected })

        await module.sessionDidClose("another")
        #expect(!transport.connections[0].isClosed)
        await module.sessionDidClose(session.id)

        #expect(transport.connections[0].isClosed && display.isClosed)
        #expect(module.screen.current == nil)
        await model.configurationChanged()
        #expect(model.link.status == .idle, "A model let go never connects again")
    }

    @Test(.timeLimit(.minutes(1))) func stopDisconnectsAndIsSafeAnyTime() async throws {
        let transport = FakeTransport()
        let module = try await module(transport: transport)
        await module.stop()
        await module.appWillEnterForeground()
        let model = module.screen.model(for: session)
        await model.appear()
        #expect(await eventually { model.link.status == .connected })

        await module.stop()
        await module.stop()

        #expect(transport.connections[0].isClosed && model.link.status == .idle)
    }

    @Test(.timeLimit(.minutes(1))) func settingsFromANewerBuildFailTheStartAndStay() async throws {
        let newer = StoredModuleSettings(schemaVersion: 2, payload: Data("{}".utf8))
        let settings = MemorySettingsStorage(newer)
        let module = TerminalModule(context: testContext(settings: settings), tokens: MemoryTokenStore(), transport: FakeTransport(), makeDisplay: { FakeDisplay() })

        await #expect(throws: ModuleSettingsError.schemaMismatch(stored: 2, expected: 1)) { try await module.start() }
        #expect(settings.current == newer)
    }

    @Test func aFailedHandshakeSaysWhy() {
        typealias Connection = URLSessionTerminalConnection
        #expect(Connection.reason(status: 401, error: URLError(.badServerResponse)) == .unauthorized)
        #expect(Connection.reason(status: 404, error: URLError(.badServerResponse)) == .refused(status: 404))
        guard case .unreachable = Connection.reason(status: nil, error: URLError(.cannotConnectToHost)) else { Issue.record("not unreachable"); return }
    }

    @Test(.timeLimit(.minutes(1))) func aRealHostStartsItToReadyAndAClosedSessionDisconnects() async throws {
        let transport = FakeTransport(), display = FakeDisplay()
        let tokens = MemoryTokenStore(testToken)
        let entry = ModuleEntry(descriptor: TerminalModule.descriptor, storageMigration: nil, cleanupExternalData: nil) {
            TerminalModule(context: $0, tokens: tokens, transport: transport, makeDisplay: { display })
        }
        let id = TerminalModule.descriptor.id
        let host = ModuleHost(registry: try ModuleRegistry([entry]))
        await host.start(in: TerminalWorkspace())
        #expect(await eventually { host.health(id) == .ready })

        let module = try #require(host.module(id) as? TerminalModule)
        try await module.configuration.save(serverURL: testEndpoint.url, token: nil)
        await host.open(id)
        let session = try #require(host.session(for: id))
        let model = module.screen.model(for: session)
        await model.appear()
        #expect(await eventually { model.link.status == .connected })

        await host.closeSession(session.id)
        // A barrier: this hook runs after the close's in the module's lane.
        await host.deliver(.didReceiveMemoryWarning)

        #expect(transport.connections[0].isClosed && display.isClosed)
        #expect(module.screen.current == nil)
        #expect(host.health(id) == .ready)
        await host.stopAll()
    }

    /// Leaving to copy the token locks the app, and the shell then builds the settings screen again.
    @Test(.timeLimit(.minutes(1))) func whatIsTypedInSettingsOutlivesARebuildUntilItIsSaved() async throws {
        let module = try await module()
        _ = module.makeSettingsView()
        let form = try #require(module.settingsForm)
        await form.load()
        #expect(form.serverURL == testEndpoint.url.absoluteString)
        form.serverURL = "wss://typed.example/v1/terminal"
        form.token = "typed"

        _ = module.makeSettingsView()
        await form.load()

        #expect(module.settingsForm === form)
        #expect(form.serverURL == "wss://typed.example/v1/terminal" && form.token == "typed")

        await form.save()
        try await module.configuration.save(serverURL: testEndpoint.url, token: "elsewhere")
        await form.load()
        #expect(form.serverURL == testEndpoint.url.absoluteString, "With nothing unsaved it shows what is saved now")

        await module.stop()
        #expect(module.settingsForm == nil)
    }

    /// An address typed in Settings and abandoned, then another server saved on the Terminal's screen.
    @Test(.timeLimit(.minutes(1))) func anAddressAbandonedInSettingsGivesWayToTheOneSavedSince() async throws {
        let module = try await module()
        _ = module.makeSettingsView()
        let form = try #require(module.settingsForm)
        await form.load()
        form.serverURL = "wss://abandoned.example/v1/terminal"
        let next = URL(string: "wss://next.example/v1/terminal")!
        try await module.configuration.save(serverURL: next, token: "first")

        _ = module.makeSettingsView()
        await form.load()
        #expect(form.serverURL == next.absoluteString && !form.hasEdits)
        form.token = "second"
        await form.save()

        #expect(try await module.configuration.load().endpoint == TerminalEndpoint(url: next, token: "second"))
    }
}
