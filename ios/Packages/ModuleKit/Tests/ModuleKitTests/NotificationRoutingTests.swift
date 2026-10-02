import Foundation
import SwiftUI
import Testing
import ModuleKit
@testable import ModuleHost

/// Opening what a notification points at: a valid destination, the module root for a stale one, or nothing when the
/// module can't run. Unlocking first is the app's part; the host only ever routes inside the open workspace.
@MainActor struct NotificationRoutingTests {
    let timer = ManualTimer()
    let log = ModuleLog()

    private func host(_ entries: [ModuleEntry]) throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry(entries), sleep: timer.sleep)
    }

    private func post(_ workspace: FakeWorkspace, from id: String, destination: String?) async throws -> String {
        try await workspace.inbox.add(ModuleNotification(title: "T", body: "", destination: destination), from: ModuleID(id)).id
    }

    @Test func anAcceptedDestinationOpensTheModuleThereAndMarksTheEntryRead() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.router"])
        let host = try host([RoutingModule.entry(id: "dev.router", accepts: ["items/1"])])
        let id = try await post(workspace, from: "dev.router", destination: "items/1")
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.router")) == .ready }

        let route = await host.openNotification(id)

        #expect(route == .opened(ModuleID("dev.router"), destination: "items/1"))
        #expect(host.openModule == ModuleID("dev.router"))
        #expect(host.session(for: ModuleID("dev.router"))?.destination == "items/1")
        #expect(workspace.inbox.records.first?.isRead == true)
    }

    @Test func aStaleDestinationOpensTheModuleRoot() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.router"])
        let host = try host([RoutingModule.entry(id: "dev.router", accepts: ["items/1"])])
        let id = try await post(workspace, from: "dev.router", destination: "items/deleted")
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.router")) == .ready }

        let route = await host.openNotification(id)

        #expect(route == .opened(ModuleID("dev.router"), destination: nil))
        #expect(host.session(for: ModuleID("dev.router"))?.destination == nil)
    }

    @Test func aModuleWithoutRoutingAlwaysOpensAtItsRoot() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.plain"])
        let host = try host([.scripted(id: "dev.plain", name: "Plain", log: log)])
        let id = try await post(workspace, from: "dev.plain", destination: "anything")
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.plain")) == .ready }

        #expect(await host.openNotification(id) == .opened(ModuleID("dev.plain"), destination: nil))
    }

    /// From the ISA-26 review: the entry used to be marked read even though its module never opened.
    @Test func aDisabledModuleIsUnavailableAndItsEntryStaysUnread() async throws {
        let workspace = FakeWorkspace(enabled: [])
        let host = try host([RoutingModule.entry(id: "dev.router", accepts: ["items/1"])])
        let id = try await post(workspace, from: "dev.router", destination: "items/1")
        await host.start(in: workspace)

        #expect(await host.openNotification(id) == .moduleUnavailable(ModuleID("dev.router")))
        #expect(host.openModule == nil)
        #expect(workspace.inbox.records.first?.isRead == false)
    }

    /// From the ISA-26 review: a lock while the route waited for a starting module must leave nothing behind.
    @Test func aLockWhileWaitingForTheModuleAbandonsTheRoute() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.slow"])
        let startHeld = Gate()
        let host = try host([.scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(startHeld) }])
        let id = try await post(workspace, from: "dev.slow", destination: nil)
        await host.start(in: workspace)

        let routing = Task { await host.openNotification(id) }
        await eventually { log.made("dev.slow") == 1 }
        let locking = Task { await host.stopAll() }
        startHeld.open()
        await locking.value

        #expect(await routing.value == .abandoned)
        #expect(host.openModule == nil)
        #expect(workspace.inbox.records.first?.isRead == false)
    }

    @Test func aModuleThatNeverFinishesStartingIsUnavailableAfterTheLimit() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.stuck"])
        let startHeld = Gate()
        let host = try host([.scripted(id: "dev.stuck", name: "Stuck", log: log) { .ignoreCancellationUntil(startHeld) }])
        let id = try await post(workspace, from: "dev.stuck", destination: nil)
        await host.start(in: workspace)
        let before = timer.limitRequests

        let routing = Task { await host.openNotification(id) }
        await eventually { timer.limitRequests >= before + 1 }
        timer.fire()

        #expect(await routing.value == .moduleUnavailable(ModuleID("dev.stuck")))
        startHeld.open()
    }

    @Test func aNotificationForTheModuleAlreadyOpenAppliesItsDestination() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.router"])
        let host = try host([RoutingModule.entry(id: "dev.router", accepts: ["items/1"])])
        let id = try await post(workspace, from: "dev.router", destination: "items/1")
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.router")) == .ready }
        await host.open(ModuleID("dev.router"))
        #expect(host.session(for: ModuleID("dev.router"))?.destination == nil)

        #expect(await host.openNotification(id) == .opened(ModuleID("dev.router"), destination: "items/1"))
        #expect(host.session(for: ModuleID("dev.router"))?.destination == "items/1")
    }

    @Test func aModuleMissingFromThisBuildIsUnavailable() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.router"])
        let host = try host([RoutingModule.entry(id: "dev.router", accepts: [])])
        let id = try await post(workspace, from: "dev.gone", destination: nil)
        await host.start(in: workspace)

        #expect(await host.openNotification(id) == .moduleUnavailable(ModuleID("dev.gone")))
    }

    @Test func anUnknownEntryIsNotFound() async throws {
        let workspace = FakeWorkspace(enabled: [])
        let host = try host([RoutingModule.entry(id: "dev.router", accepts: [])])
        await host.start(in: workspace)

        #expect(await host.openNotification("N9999") == .notFound)
    }

    @Test func withNoWorkspaceNothingIsRouted() async throws {
        let host = try host([RoutingModule.entry(id: "dev.router", accepts: [])])
        #expect(await host.openNotification("N0001") == .notFound)
    }

    /// Right after unlock the module is usually still starting; the tap waits for it rather than failing.
    @Test func aModuleStillStartingIsWaitedFor() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.slow"])
        let startHeld = Gate()
        let host = try host([.scripted(id: "dev.slow", name: "Slow", log: log) { .waitFor(startHeld) }])
        let id = try await post(workspace, from: "dev.slow", destination: nil)
        await host.start(in: workspace)

        let routing = Task { await host.openNotification(id) }
        await eventually { log.made("dev.slow") == 1 }
        startHeld.open()

        #expect(await routing.value == .opened(ModuleID("dev.slow"), destination: nil))
    }

    @Test func aModuleThatFailsToStartIsUnavailable() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.broken"])
        let host = try host([.scripted(id: "dev.broken", name: "Broken", log: log) { .fail }])
        let id = try await post(workspace, from: "dev.broken", destination: nil)
        await host.start(in: workspace)

        #expect(await host.openNotification(id) == .moduleUnavailable(ModuleID("dev.broken")))
    }

    @Test func theDestinationEndsWithTheScreenItOpened() async throws {
        let workspace = FakeWorkspace(enabled: ["dev.router"])
        let host = try host([RoutingModule.entry(id: "dev.router", accepts: ["items/1"])])
        let id = try await post(workspace, from: "dev.router", destination: "items/1")
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.router")) == .ready }
        _ = await host.openNotification(id)

        host.closeScreen()
        await host.open(ModuleID("dev.router"))

        #expect(host.session(for: ModuleID("dev.router"))?.destination == nil, "Opening from Home again starts at the root")
    }
}

/// A module that accepts a fixed set of destinations.
private final class RoutingModule: ShellModule, ShellModuleRouting {
    let accepted: Set<String>
    init(accepted: Set<String>) { self.accepted = accepted }

    static func entry(id: String, accepts: Set<String>) -> ModuleEntry {
        let descriptor = ModuleDescriptor(id: ModuleID(id), displayName: "Router", systemImage: "square", releaseVersion: "1.0.0", storageSchemaVersion: 1, settingsSchemaVersion: 1, enabledByDefault: true)
        return ModuleEntry(descriptor: descriptor) { _ in RoutingModule(accepted: accepts) }
    }

    func accepts(destination: String) -> Bool { accepted.contains(destination) }
    func start() async throws {}
    func stop() async {}
    @MainActor func makeRootView(session: ModuleSession) -> AnyView { AnyView(EmptyView()) }
}
