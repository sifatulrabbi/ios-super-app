import Foundation
import ModuleKit
import Observation

/// The proxy a VPN page goes through, as the shell got it for this account. The password is short-lived and names no one.
public struct BrowserProxy: Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let username: String
    public let password: String
    public let expiresAt: Date
    /// The VPN location's name, for Settings only.
    public let region: String

    public init(host: String, port: UInt16, username: String, password: String, expiresAt: Date, region: String) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.expiresAt = expiresAt
        self.region = region
    }
}

public enum BrowserProxyError: Error, Equatable, Sendable {
    /// The server doesn't let this account use the VPN.
    case notAllowed
    /// No login, no proxy, or its tunnel is down. Trying again may work.
    case unavailable
}

/// Gets the account a working proxy. The app implements it, since only the app holds the sign-in; the Browser never sees
/// one. Throws `BrowserProxyError`, `.unavailable` also when the proxy answers but its VPN tunnel is down.
public protocol BrowserProxyProvider: Sendable {
    @MainActor func connect() async throws -> BrowserProxy
}

/// Settings > Browser. Version 1's shape is `{"vpnEnabled": Bool}`.
enum BrowserSettings: ModuleSettingsDefinition {
    struct Value: Codable, Sendable, Equatable {
        var vpnEnabled: Bool
    }

    static let defaultValue = Value(vpnEnabled: false)
    static let schemaVersion = 1
}

/// Which way the Browser's pages go: the phone's regular internet, or the VPN. It is the engine the screen makes pages
/// with, so the rule is kept in one place: **with the VPN on, no page can be made until there is a proxy**, and never one
/// on the direct store.
///
/// Each way has an engine, and so a WebKit store, of its own. Switching picks the other engine; it never changes a live
/// store's proxy from none to one, which WebKit doesn't apply to connections already open. The caller lets every page go
/// before a switch (`BrowserScreenModel.releaseAllPages`).
@MainActor @Observable final class BrowserConnection: BrowserEngine {
    enum State: Equatable {
        /// The VPN is off.
        case direct
        case connecting
        case vpn(region: String)
        case failed(BrowserProxyError)
    }

    private(set) var state = State.direct
    @ObservationIgnored private let direct: (any BrowserEngine)?
    @ObservationIgnored private let vpn: (any BrowserVPNEngine)?
    @ObservationIgnored private let proxies: (any BrowserProxyProvider)?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// Advanced by every switch, connect and shutdown, so an answer to an older attempt changes nothing.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var renewal: Task<Void, Never>?
    @ObservationIgnored private var checking: Task<Void, Never>?
    @ObservationIgnored private var isConnecting = false
    @ObservationIgnored private var isShutDown = false

    static let renewalRetry = Duration.seconds(60)
    /// How long a failed check waits before it asks once more: the network is often not back yet when the app is.
    nonisolated static let checkRetry = Duration.seconds(2)

    /// Nonisolated, so the module's nonisolated `init` can build it; it only keeps what it is given.
    nonisolated init(
        direct: (any BrowserEngine)?,
        vpn: (any BrowserVPNEngine)?,
        proxies: (any BrowserProxyProvider)?,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.direct = direct
        self.vpn = vpn
        self.proxies = proxies
        self.now = now
        self.sleep = sleep
    }

    var isVPNOn: Bool { state != .direct }
    /// The VPN is on but not connected, so nothing may load.
    var blocksPages: Bool {
        switch state {
        case .direct, .vpn: false
        case .connecting, .failed: true
        }
    }

    /// Turns the VPN on (then `connect()` has to run) or off. Every page must already be gone.
    func setVPN(_ on: Bool) {
        guard !isShutDown, on != isVPNOn else { return }
        attempt += 1
        isConnecting = false
        renewal?.cancel()
        checking?.cancel()
        state = on ? .connecting : .direct
    }

    /// Gets a proxy and gives it to the VPN engine. Does nothing with the VPN off, already connected, or connecting.
    func connect() async {
        guard !isShutDown, blocksPages, !isConnecting else { return }
        attempt += 1
        let mine = attempt
        isConnecting = true
        defer { if mine == attempt { isConnecting = false } }
        state = .connecting
        let result = await fetch()
        guard mine == attempt else { return }
        switch result {
        case let .success(proxy): use(proxy)
        case let .failure(error): state = .failed(error)
        }
    }

    /// Asks, in the background, whether a connected VPN still works, and renews its login on the way. When it doesn't, the
    /// VPN's own screen takes the page's place; the page is kept and shows again once the VPN connects.
    func check() {
        guard !isShutDown, checking == nil, case .vpn = state else { return }
        let mine = attempt
        let sleep = sleep
        checking = Task { [weak self] in
            defer { self?.checking = nil }
            var result = await self?.fetch()
            if case .failure = result {
                do { try await sleep(Self.checkRetry) } catch { return }
                result = await self?.fetch()
            }
            guard let self, let result, !Task.isCancelled, mine == self.attempt else { return }
            switch result {
            case let .success(proxy): self.use(proxy)
            case let .failure(error):
                self.attempt += 1
                self.renewal?.cancel()
                self.state = .failed(error)
            }
        }
    }

    private func fetch() async -> Result<BrowserProxy, BrowserProxyError> {
        guard let proxies, let vpn else { return .failure(.unavailable) }
        do {
            try await vpn.prepare()
            return .success(try await proxies.connect())
        } catch {
            return .failure(error as? BrowserProxyError ?? .unavailable)
        }
    }

    private func use(_ proxy: BrowserProxy) {
        vpn?.use(proxy)
        state = .vpn(region: proxy.region)
        renew(after: proxy)
    }

    /// Gets a new login halfway through the current one's life, so pages never meet an expired one. A failure keeps the
    /// current login and tries again in a minute; if it expires first, the proxy refuses and pages fail, never go direct.
    private func renew(after proxy: BrowserProxy) {
        renewal?.cancel()
        let mine = attempt
        let half = Duration.seconds(max(proxy.expiresAt.timeIntervalSince(now()) / 2, 60))
        let sleep = sleep
        renewal = Task { [weak self] in
            var wait = half
            while true {
                do { try await sleep(wait) } catch { return }
                guard let self, mine == self.attempt else { return }
                let result = await self.fetch()
                guard !Task.isCancelled, mine == self.attempt else { return }
                if case let .success(next) = result {
                    self.use(next)
                    return
                }
                wait = Self.renewalRetry
            }
        }
    }

    // MARK: BrowserEngine

    func makePage() throws -> any BrowserPage {
        switch state {
        case .direct:
            guard let direct else { throw BrowserStoreIDError.invalidWorkspaceID }
            return try direct.makePage()
        case .vpn:
            guard let vpn else { throw BrowserEngineError.noProxy }
            return try vpn.makePage()
        case .connecting, .failed:
            throw BrowserEngineError.noProxy
        }
    }

    func shutDown() {
        isShutDown = true
        attempt += 1
        renewal?.cancel()
        checking?.cancel()
        direct?.shutDown()
        vpn?.shutDown()
    }
}
