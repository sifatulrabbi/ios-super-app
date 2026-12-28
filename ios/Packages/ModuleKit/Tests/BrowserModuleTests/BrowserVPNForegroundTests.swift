import Foundation
import Testing
import ModuleKit
@testable import BrowserModule

/// Connects after `delay`, and stops with an error when its task is cancelled, as URLSession does.
@MainActor private final class SlowProxies: BrowserProxyProvider {
    private(set) var started = 0
    private let delay: Duration
    private let proxy: BrowserProxy

    init(delay: Duration, proxy: BrowserProxy) {
        self.delay = delay
        self.proxy = proxy
    }

    func connect() async throws -> BrowserProxy {
        started += 1
        do { try await Task.sleep(for: delay) } catch { throw BrowserProxyError.unavailable }
        return proxy
    }
}

@MainActor struct BrowserVPNForegroundTests {
    private let proxy = BrowserProxy(host: "proxy.example", port: 443, username: "phone", password: "token", expiresAt: .now + 43_200, region: "United States")

    private func started(_ proxies: any BrowserProxyProvider) async throws -> BrowserModule {
        let context = try TestServices().context()
        try await context.settings.set(.init(vpnEnabled: true), for: BrowserSettings.self)
        let module = BrowserModule(context: context, engine: FakeBrowserEngine(), vpnEngine: FakeVPNEngine(), proxies: proxies, repository: InMemoryBrowserTabRepository(SavedTabs(tabs: [], selectedID: nil)))
        try await module.start()
        return module
    }

    /// The host cancels a hook that runs too long. That must not end a connect that is slow but works.
    @Test(.timeLimit(.minutes(1))) func aForegroundHookCutShortDoesNotEndASlowConnect() async throws {
        let proxies = SlowProxies(delay: .milliseconds(600), proxy: proxy)
        let module = try await started(proxies)
        #expect(await eventually { proxies.started == 1 })

        let hook = Task { await module.appWillEnterForeground() }
        try await Task.sleep(for: .milliseconds(200))
        hook.cancel()
        await hook.value

        #expect(await eventually { module.connection.state != .connecting })
        #expect(module.connection.state == .vpn(region: "United States"))
        #expect(proxies.started == 1, "The connect already running is kept")
        await module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func comingBackToTheAppNoticesALostVPN() async throws {
        let proxies = FakeProxies()
        proxies.automatic = .success(proxy)
        let module = try await started(proxies)
        #expect(await eventually { module.connection.state == .vpn(region: "United States") })

        proxies.automatic = .failure(.unavailable)
        await module.appWillEnterForeground()

        #expect(await eventually { module.connection.state == .failed(.unavailable) })
        await module.stop()
    }

    /// The network often isn't back yet when the app is.
    @Test(.timeLimit(.minutes(1))) func oneFailedCheckIsAskedAgainBeforeTheVPNCountsAsLost() async throws {
        let (vpn, proxies) = (FakeVPNEngine(), FakeProxies())
        let connection = BrowserConnection(direct: FakeBrowserEngine(), vpn: vpn, proxies: proxies, sleep: { duration in
            guard duration == BrowserConnection.checkRetry else { return try await Task.sleep(for: .seconds(3_600)) }
        })
        proxies.automatic = .success(proxy)
        connection.setVPN(true)
        await connection.connect()

        proxies.automatic = nil
        connection.check()
        connection.check()
        #expect(await eventually { proxies.pending == 1 })
        proxies.answer(.failure(BrowserProxyError.unavailable))
        #expect(await eventually { proxies.connects == 3 && proxies.pending == 1 })
        proxies.answer(.success(proxy))
        #expect(await eventually { vpn.proxies.count == 2 })
        #expect(connection.state == .vpn(region: "United States"))
        connection.shutDown()
    }

    @Test(.timeLimit(.minutes(1))) func aFailedPageChecksTheVPNAndComesBackWithIt() async throws {
        let (vpn, proxies) = (FakeVPNEngine(), FakeProxies())
        proxies.automatic = .success(proxy)
        let context = try TestServices().context()
        try await context.settings.set(.init(vpnEnabled: true), for: BrowserSettings.self)
        let url = try #require(URL(string: "https://one.example/"))
        let id = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
        let module = BrowserModule(context: context, engine: FakeBrowserEngine(), vpnEngine: vpn, proxies: proxies, repository: InMemoryBrowserTabRepository(SavedTabs(tabs: [SavedTab(id: id, url: url, title: "One")], selectedID: id)))
        try await module.start()
        _ = module.makeRootView(session: ModuleSession(id: "S1"))
        let model = try #require(module.screen.current)
        await model.load()
        #expect(await eventually { !model.isBlocked })
        model.preparePage()
        try #require(vpn.pages.count == 1)

        proxies.automatic = .failure(.unavailable)
        vpn.pages[0].send(.failed(.cannotConnect, failingURL: url))
        #expect(await eventually { model.isBlocked })
        #expect(module.connection.state == .failed(.unavailable))

        proxies.automatic = .success(proxy)
        await model.retryVPN()
        #expect(!model.isBlocked)
        #expect(vpn.pages.count == 1 && !vpn.pages[0].isClosed, "The page was kept")
        await module.stop()
    }
}
