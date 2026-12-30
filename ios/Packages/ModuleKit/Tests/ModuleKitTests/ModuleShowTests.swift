import Foundation
import Synchronization
import SwiftUI
import Testing
import ModuleKit
@testable import ModuleHost

/// ISA-57: one shell route to show a module's screen at a destination (`ModuleHost.route(to:destination:)`), which
/// notification taps, a module showing its own screen (`ShellInteraction.open(destination:)`), and later the in-app agent
/// all go through. A module can only bring its own screen forward; to show another module, it calls that module's
/// capability, and that module shows itself.
@MainActor struct ModuleShowTests {
    let log = ModuleLog()
    let timer = ManualTimer()
    private let router = ModuleID("dev.router")
    private let other = ModuleID("dev.other")

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), sleep: timer.sleep)
    }

    /// A ready host with the router module (accepting `items/1`) and a plain module, both enabled.
    private func readyHost() async throws -> (ModuleHost, FakeWorkspace) {
        let host = try host([
            ShowingModule.entry(id: router.rawValue, accepts: ["items/1"], log: log),
            .scripted(id: other.rawValue, name: "Other", log: log),
        ])
        let workspace = FakeWorkspace(enabled: [router.rawValue, other.rawValue])
        await host.start(in: workspace)
        await eventually { host.health(router) == .ready && host.health(other) == .ready }
        return (host, workspace)
    }

    // MARK: The shell's route

    @Test func routeShowsAModuleAtADestinationItAccepts() async throws {
        let (host, _) = try await readyHost()
        await host.open(other)

        #expect(await host.route(to: router, destination: "items/1") == .opened(router, destination: "items/1"))
        #expect(host.openModule == router)
        #expect(host.session(for: router)?.destination == "items/1")
    }

    @Test func routeShowsTheRootForADestinationTheModuleDoesNotAccept() async throws {
        let (host, _) = try await readyHost()

        #expect(await host.route(to: router, destination: "items/gone") == .opened(router, destination: nil))
        #expect(await host.route(to: other, destination: "anything") == .opened(other, destination: nil), "No routing: always the root")
        #expect(host.session(for: other)?.destination == nil)
    }

    @Test func routeToADisabledOrUnknownModuleIsUnavailable() async throws {
        let host = try host([ShowingModule.entry(id: router.rawValue, accepts: [], log: log)])
        await host.start(in: FakeWorkspace(enabled: []))

        #expect(await host.route(to: router, destination: nil) == .moduleUnavailable(router))
        #expect(await host.route(to: ModuleID("dev.missing"), destination: nil) == .moduleUnavailable(ModuleID("dev.missing")))
        #expect(host.openModule == nil)
    }

    @Test func routeWithNoWorkspaceIsUnavailable() async throws {
        let host = try host([ShowingModule.entry(id: router.rawValue, accepts: [], log: log)])
        #expect(await host.route(to: router, destination: nil) == .moduleUnavailable(router))
    }

    /// Right after unlock a module is usually still starting; the route waits for it, as a notification tap does.
    @Test func routeWaitsForAModuleStillStarting() async throws {
        let startHeld = Gate()
        let host = try host([.scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(startHeld) }])
        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))

        let routing = Task { await host.route(to: ModuleID("dev.slow"), destination: nil) }
        await eventually { log.made("dev.slow") == 1 }
        startHeld.open()

        #expect(await routing.value == .opened(ModuleID("dev.slow"), destination: nil))
    }

    @Test func aLockWhileWaitingAbandonsTheRoute() async throws {
        let startHeld = Gate()
        let host = try host([.scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(startHeld) }])
        await host.start(in: FakeWorkspace(enabled: ["dev.slow"]))

        let routing = Task { await host.route(to: ModuleID("dev.slow"), destination: nil) }
        await eventually { log.made("dev.slow") == 1 }
        let locking = Task { await host.stopAll() }
        startHeld.open()
        await locking.value

        #expect(await routing.value == .abandoned)
        #expect(host.openModule == nil)
    }

    // MARK: A module showing its own screen

    /// What OpenURL does from another module's call: the Browser shows itself, over whatever was open.
    @Test func aModuleShowsItsOwnScreenAtADestinationAndGetsTheSessionShowing() async throws {
        let (host, _) = try await readyHost()
        await host.open(other)
        let shell = try #require(log.context(router.rawValue)).shell

        let session = await shell.open(destination: "items/1")

        #expect(host.openModule == router)
        #expect(session == host.session(for: router))
        #expect(session?.destination == "items/1")
    }

    @Test func aModuleShowsItsRootForADestinationItDoesNotAccept() async throws {
        let (host, _) = try await readyHost()
        let shell = try #require(log.context(router.rawValue)).shell

        let session = await shell.open(destination: "items/gone")

        #expect(host.openModule == router)
        #expect(session != nil)
        #expect(session?.destination == nil)
    }

    /// Every open is a new opening of the screen, even to the destination already showing, so the screen can tell a second
    /// route from a lock's rebuild (which reads the same session again). The session itself stays.
    @Test func eachRouteIsANewOpeningAndARebuildIsNot() async throws {
        let (host, _) = try await readyHost()

        #expect(await host.route(to: router, destination: "items/1") == .opened(router, destination: "items/1"))
        let first = try #require(host.session(for: router))
        #expect(host.session(for: router) == first, "A rebuild reads the same opening")
        #expect(await host.route(to: router, destination: "items/1") == .opened(router, destination: "items/1"))
        let second = try #require(host.session(for: router))

        #expect(second.id == first.id)
        #expect(second.opening > first.opening)
    }

    /// The open keeps the session the shell already holds, so the module's screen model (one per session) stays.
    @Test func showingAgainReusesTheOpenSession() async throws {
        let (host, _) = try await readyHost()
        let shell = try #require(log.context(router.rawValue)).shell

        let first = await shell.open(destination: nil)
        let second = await shell.open(destination: "items/1")

        #expect(first?.id == second?.id)
    }

    /// A finished run (a failed start, then Retry) can't bring the screen forward; the running instance can.
    @Test func aClosedRunCannotShowItsScreen() async throws {
        let attempts = Mutex(0)
        let host = try host([.scripted(id: "dev.flaky", name: "Flaky", log: log) {
            attempts.withLock { $0 += 1; return $0 } == 1 ? .fail : .succeed
        }])
        let id = ModuleID("dev.flaky")
        await host.start(in: FakeWorkspace(enabled: ["dev.flaky"]))
        await eventually { host.health(id) == .failed(ModuleFailure(.startupFailed)) }
        let oldShell = try #require(log.context("dev.flaky")).shell
        host.retry(id)
        await eventually { host.health(id) == .ready }

        #expect(await oldShell.open(destination: nil) == nil)
        #expect(host.openModule == nil)
        #expect(await log.context("dev.flaky")?.shell.open(destination: nil) != nil)
        #expect(host.openModule == id)
    }

    /// A module that is running needs no waiting: its own open doesn't queue behind its lane, so even a hook of its own
    /// (which holds the lane) can show its screen without waiting for itself.
    @Test func aModuleShowsItsScreenFromInsideItsOwnHook() async throws {
        let shown = Mutex<ModuleSession?>(nil)
        let host = try host([ShowingModule.entry(id: router.rawValue, accepts: [], log: log, onBackground: { shell in
            let session = await shell.open(destination: nil)
            shown.withLock { $0 = session }
        })])
        await host.start(in: FakeWorkspace(enabled: [router.rawValue]))
        await eventually { host.health(router) == .ready }

        await host.deliver(.didEnterBackground)

        #expect(shown.withLock { $0 } != nil)
        #expect(host.openModule == router)
    }
}

/// A module that accepts a fixed set of destinations and keeps its context, so a test can use its shell as the module
/// would. `onBackground` runs inside its background hook, in its lane.
private final class ShowingModule: ShellModule, ShellModuleRouting, ShellModuleLifecycle {
    let accepted: Set<String>
    let context: ModuleContext
    let onBackground: (@MainActor @Sendable (ShellInteraction) async -> Void)?

    init(context: ModuleContext, accepted: Set<String>, onBackground: (@MainActor @Sendable (ShellInteraction) async -> Void)?) {
        self.context = context
        self.accepted = accepted
        self.onBackground = onBackground
    }

    static func entry(id: String, accepts: Set<String>, log: ModuleLog, onBackground: (@MainActor @Sendable (ShellInteraction) async -> Void)? = nil) -> ModuleEntry {
        let descriptor = ModuleDescriptor(id: ModuleID(id), displayName: "Router", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, enabledByDefault: true)
        return ModuleEntry(descriptor: descriptor) { context in
            log.record(context)
            return ShowingModule(context: context, accepted: accepts, onBackground: onBackground)
        }
    }

    func accepts(destination: String) -> Bool { accepted.contains(destination) }
    func start() async throws {}
    func stop() async {}
    func appDidEnterBackground() async { await onBackground?(context.shell) }
    @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(EmptyView()) }
}
