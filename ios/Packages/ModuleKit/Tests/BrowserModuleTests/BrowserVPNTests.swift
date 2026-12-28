import Foundation
import Synchronization
import Testing
import WebKit
import ModuleKit
@testable import BrowserModule

/// Answers each `connect()` when the test says so.
@MainActor final class FakeProxies: BrowserProxyProvider {
    private var waiting: [CheckedContinuation<BrowserProxy, any Error>] = []
    private(set) var connects = 0
    var automatic: Result<BrowserProxy, BrowserProxyError>?

    nonisolated init() {}

    func connect() async throws -> BrowserProxy {
        connects += 1
        if let automatic { return try automatic.get() }
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }

    var pending: Int { waiting.count }
    func answer(_ result: Result<BrowserProxy, any Error>) { waiting.removeFirst().resume(with: result) }
}

@MainActor final class FakeVPNEngine: BrowserVPNEngine {
    let base = FakeBrowserEngine()
    private(set) var proxies: [BrowserProxy] = []
    nonisolated init() {}
    var pages: [FakeBrowserPage] { base.pages }
    var prepareError: (any Error)?
    func prepare() async throws { if let prepareError { throw prepareError } }
    func use(_ proxy: BrowserProxy) { proxies.append(proxy) }
    func makePage() throws -> any BrowserPage {
        guard !proxies.isEmpty else { throw BrowserEngineError.noProxy }
        return try base.makePage()
    }
    func shutDown() { base.shutDown() }
}

@MainActor struct BrowserVPNTests {
    private let one = URL(string: "https://one.example/")!
    private nonisolated static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func proxy(_ password: String = "token", life: TimeInterval = 7_200) -> BrowserProxy {
        BrowserProxy(host: "proxy.example", port: 443, username: "phone", password: password, expiresAt: Self.start + life, region: "United States")
    }

    private struct Running {
        let module: BrowserModule
        let model: BrowserScreenModel
        let direct: FakeBrowserEngine
        let vpn: FakeVPNEngine
        let proxies: FakeProxies
        let settings: ModuleSettings
    }

    /// A started module with one saved tab on `one`, its screen shown.
    private func run(vpnOn: Bool, answer: Result<BrowserProxy, BrowserProxyError>? = nil) async throws -> Running {
        let services = try TestServices()
        let context = services.context()
        try await context.settings.set(.init(vpnEnabled: vpnOn), for: BrowserSettings.self)
        let (direct, vpn, proxies) = (FakeBrowserEngine(), FakeVPNEngine(), FakeProxies())
        proxies.automatic = answer
        let id = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
        let module = BrowserModule(context: context, engine: direct, vpnEngine: vpn, proxies: proxies, repository: InMemoryBrowserTabRepository(SavedTabs(tabs: [SavedTab(id: id, url: one, title: "One")], selectedID: id)))
        try await module.start()
        _ = module.makeRootView(session: ModuleSession(id: "S1"))
        let model = try #require(module.screen.current)
        await model.load()
        model.preparePage()
        return Running(module: module, model: model, direct: direct, vpn: vpn, proxies: proxies, settings: context.settings)
    }

    @Test(.timeLimit(.minutes(1))) func theVPNIsOffByDefaultAndPagesUseTheRegularInternet() async throws {
        #expect(!BrowserSettings.defaultValue.vpnEnabled)
        let r = try await run(vpnOn: false)
        #expect(r.direct.pages.map(\.calls) == [[.load(one)]])
        #expect(r.proxies.connects == 0)
        await r.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func withTheVPNOnNothingLoadsUntilThereIsAProxy() async throws {
        let r = try await run(vpnOn: true)
        #expect(await eventually { r.proxies.pending == 1 })
        #expect(r.model.isBlocked)
        search(r.model, for: one)
        r.model.openTab()
        r.model.reload()
        #expect(r.model.tabs.count == 1)
        #expect(r.direct.pages.isEmpty && r.vpn.pages.isEmpty)

        r.proxies.answer(.success(proxy()))

        #expect(await eventually { !r.vpn.pages.isEmpty })
        #expect(r.vpn.proxies == [proxy()])
        #expect(r.vpn.pages.map(\.calls) == [[.load(one)]])
        #expect(r.direct.pages.isEmpty, "Never a direct page")
        #expect(r.module.connection.state == .vpn(region: "United States"))
        await r.module.stop()
        #expect(r.vpn.base.shutDownCount == 1 && r.direct.shutDownCount == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [BrowserProxyError.unavailable, .notAllowed]) func aVPNThatCantConnectNeverFallsBack(_ error: BrowserProxyError) async throws {
        let r = try await run(vpnOn: true, answer: .failure(error))
        #expect(await eventually { r.module.connection.state == .failed(error) })
        r.model.preparePage()
        #expect(r.direct.pages.isEmpty && r.vpn.pages.isEmpty)
        #expect(!r.model.pageUnavailable, "It may still connect")

        r.proxies.automatic = .success(proxy())
        await r.model.retryVPN()
        #expect(r.vpn.pages.map(\.calls) == [[.load(one)]])
        #expect(r.direct.pages.isEmpty)
        await r.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func comingBackToTheAppTriesAgain() async throws {
        let r = try await run(vpnOn: true, answer: .failure(.unavailable))
        #expect(await eventually { r.module.connection.state == .failed(.unavailable) })
        r.proxies.automatic = .success(proxy())
        await r.module.appWillEnterForeground()
        #expect(await eventually { r.vpn.pages.count == 1 })
        await r.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func turningItOnClosesEveryDirectPageBeforeAnythingElse() async throws {
        let r = try await run(vpnOn: false)
        r.direct.pages[0].send(.stateChanged(BrowserPageState(url: one, title: "One")))
        try await r.settings.update(BrowserSettings.self) { $0.vpnEnabled = true }
        #expect(await eventually { r.proxies.pending == 1 })
        #expect(r.direct.pages.allSatisfy { $0.isClosed })

        r.proxies.answer(.success(proxy()))
        #expect(await eventually { !r.vpn.pages.isEmpty })
        #expect(r.vpn.pages[0].calls == [.restore("history of \(one.absoluteString)")], "The tab reopens")
        #expect(r.direct.pages.count == 1)
        await r.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func turningItOffWhileConnectingDoesNotWaitAndTheLateAnswerIsIgnored() async throws {
        let r = try await run(vpnOn: true)
        #expect(await eventually { r.proxies.pending == 1 })
        await r.model.useRegularInternet()
        #expect(await eventually { !r.direct.pages.isEmpty })
        #expect(try await r.settings.value(BrowserSettings.self).vpnEnabled == false)

        r.proxies.answer(.success(proxy()))
        for _ in 0..<50 { await Task.yield() }
        #expect(r.module.connection.state == .direct)
        #expect(r.vpn.proxies.isEmpty && r.vpn.pages.isEmpty)
        await r.module.stop()
    }

    @Test(.timeLimit(.minutes(1))) func theLoginIsRenewedHalfwayAndAFailureKeepsTheOldOneAndTriesAgain() async throws {
        let waits = Mutex<[Duration]>([])
        let (vpn, proxies) = (FakeVPNEngine(), FakeProxies())
        let ticks = Ticks()
        let connection = BrowserConnection(direct: FakeBrowserEngine(), vpn: vpn, proxies: proxies, now: { Self.start }, sleep: { duration in
            waits.withLock { $0.append(duration) }
            await ticks.next()
            try Task.checkCancellation()
        })
        proxies.automatic = .success(proxy("first"))
        connection.setVPN(true)
        await connection.connect()
        #expect(await eventually { waits.withLock { $0 } == [.seconds(3_600)] })

        proxies.automatic = .failure(.unavailable)
        await ticks.fire()
        #expect(await eventually { waits.withLock { $0.count } == 2 })
        let second = waits.withLock { $0.last }
        #expect(second == BrowserConnection.renewalRetry)
        #expect(connection.state == .vpn(region: "United States"), "Still on the VPN")

        proxies.automatic = .success(proxy("second"))
        await ticks.fire()
        #expect(await eventually { vpn.proxies.map(\.password) == ["first", "second"] })
        connection.shutDown()
        await ticks.fire()
    }

    @Test(.timeLimit(.minutes(1))) func aRenewalAnsweredAfterTheVPNIsOffChangesNothing() async throws {
        let (vpn, proxies, ticks) = (FakeVPNEngine(), FakeProxies(), Ticks())
        let connection = BrowserConnection(direct: FakeBrowserEngine(), vpn: vpn, proxies: proxies, now: { Self.start }, sleep: { _ in
            await ticks.next()
            try Task.checkCancellation()
        })
        proxies.automatic = .success(proxy())
        connection.setVPN(true)
        await connection.connect()

        proxies.automatic = nil
        await ticks.fire()
        #expect(await eventually { proxies.pending == 1 })
        connection.setVPN(false)
        proxies.answer(.success(proxy("late")))
        for _ in 0..<50 { await Task.yield() }

        #expect(connection.state == .direct)
        #expect(vpn.proxies == [proxy()])
        connection.shutDown()
    }

    @Test(.timeLimit(.minutes(1))) func aVPNThatCantPrepareItsPagesMakesNone() async throws {
        let vpn = FakeVPNEngine()
        vpn.prepareError = CocoaError(.featureUnsupported)
        let proxies = FakeProxies()
        proxies.automatic = .success(proxy())
        let connection = BrowserConnection(direct: FakeBrowserEngine(), vpn: vpn, proxies: proxies)
        connection.setVPN(true)
        await connection.connect()
        #expect(connection.state == .failed(.unavailable))
        #expect(throws: BrowserEngineError.noProxy) { try connection.makePage() }
    }

    /// Through the public `init`, as the app makes it: only it picks the real engines.
    @Test(.timeLimit(.minutes(1))) func theAppsOwnModuleSendsVPNPagesThroughTheProxyOnTheVPNStore() async throws {
        let services = try TestServices()
        let context = services.context(workspaceID: "01J9ZQ3M6V8X0B2C4D5E6F7G9K")
        try await context.settings.set(.init(vpnEnabled: true), for: BrowserSettings.self)
        let proxies = FakeProxies()
        proxies.automatic = .success(proxy())
        let module = BrowserModule(context: context, proxies: proxies)
        try await module.start()
        #expect(await eventually { module.connection.state == .vpn(region: "United States") })

        // In a scope of its own, so nothing holds the store when it is removed below.
        do {
            let page = try module.connection.makePage()
            let store = try #require((page.hostView as? WKWebView)?.configuration.websiteDataStore)
            #expect(store.identifier == (try BrowserStoreID.uuid(forWorkspaceID: context.account.workspaceID, vpn: true)))
            #expect(!store.proxyConfigurations.isEmpty, "A VPN page must go through the proxy")
            page.close()
        }
        await module.stop()
        try await BrowserModule.cleanupExternalData(context.account)
    }

    /// A timer the test fires by hand; one tick lets one sleep end.
    private actor Ticks {
        private var ready = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func next() async {
            if ready > 0 { ready -= 1; return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func fire() {
            if waiting.isEmpty { ready += 1 } else { waiting.removeFirst().resume() }
        }
    }

    @Test func theVPNStoreIsAnotherStoreAndTheRegularOneKeepsItsID() throws {
        let id = BrowserStoreIDTests.workspaceA
        #expect(try BrowserStoreID.uuid(forWorkspaceID: id) == UUID(uuidString: "D1D34229-EEEB-B778-6776-E76FF20FDF64"))
        let vpn = try BrowserStoreID.uuid(forWorkspaceID: id, vpn: true)
        #expect(try BrowserStoreID.uuid(forWorkspaceID: id) != vpn)
    }

    @Test func theRealVPNEngineRefusesAPageUntilItHasAProxyAndItsRulesAndNeverFailsOver() async throws {
        let unprepared = WebKitBrowserEngine(storeID: UUID(), isVPN: true)
        unprepared.use(proxy())
        #expect(throws: BrowserEngineError.noProxy) { try unprepared.makePage() }
        let engine = WebKitBrowserEngine(storeID: UUID(), isVPN: true)
        try await engine.prepare()
        #expect(throws: BrowserEngineError.noProxy) { try engine.makePage() }
        #expect(!WebKitBrowserEngine.configuration(for: proxy()).allowFailover)
    }
}
