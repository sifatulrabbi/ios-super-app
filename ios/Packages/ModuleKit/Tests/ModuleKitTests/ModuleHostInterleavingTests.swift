import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// Small deterministic generator. A failing seed replays the same choices; the exact timing between them still depends on
/// the scheduler, so a rare failure may need a few reruns of that seed.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Drives the host through random interleavings of every public operation, timer firings, and modules that succeed,
/// fail, hang while honoring cancellation, or hang ignoring it. Whatever the order, no module may ever have two live
/// instances, and once everything settles a final stopAll must leave nothing running.
@MainActor struct ModuleHostInterleavingTests {
    private final class Gates: Sendable {
        private let all = Mutex<[Gate]>([])
        func make() -> Gate { let gate = Gate(); all.withLock { $0.append(gate) }; return gate }
        func openRandom(_ index: Int) { all.withLock { $0.isEmpty ? nil : $0[index % $0.count] }?.open() }
        func openAll() { all.withLock { $0 }.forEach { $0.open() } }
    }

    private final class Pending: Sendable {
        private let count = Mutex(0)
        var isEmpty: Bool { count.withLock { $0 == 0 } }
        func run(_ body: @escaping @MainActor () async -> Void) {
            count.withLock { $0 += 1 }
            Task { @MainActor in
                await body()
                self.count.withLock { $0 -= 1 }
            }
        }
    }

    /// Seeds run one after another: run as parallel test arguments, 150 hosts flood the main actor and starve the
    /// timing-sensitive tests in the other suites.
    @Test func noInterleavingEverRunsTwoInstancesOfAModule() async throws {
        var hooks = 0
        for seed in 0..<150 {
            hooks += try await run(seed: seed)
        }
        // The lifecycle path really took part (ISA-58), not just the starts and stops.
        #expect(hooks > 0)
    }

    /// Returns how many lifecycle hooks ran.
    private func run(seed: Int) async throws -> Int {
        var random = SplitMix64(seed: UInt64(seed))
        let log = ModuleLog()
        let timer = ManualTimer()
        let gates = Gates()
        let scriptSeeds = Mutex(SplitMix64(seed: UInt64(seed) &+ 1_000_003))
        let script: @Sendable () -> StartScript = {
            switch scriptSeeds.withLock({ Int($0.next() % 7) }) {
            case 0: return .succeed
            case 1: return .fail
            case 2: return .waitFor(gates.make())
            case 3: return .ignoreCancellationUntil(gates.make())
            // Both modules provide Echo, so runs also race for the same capability.
            case 4: return .registerEcho
            case 5: return .registerEchoThenFail
            default: return .registerEchoThenWaitFor(gates.make())
            }
        }
        // About a third of instances get a stop() that blocks until its gate opens.
        let stopGate: @Sendable () -> Gate? = { scriptSeeds.withLock { $0.next() % 3 == 0 } ? gates.make() : nil }
        // Lifecycle hooks return at once, hang honoring cancellation, or hang ignoring it.
        let hookScript: @Sendable () -> StartScript = {
            switch scriptSeeds.withLock({ Int($0.next() % 3) }) {
            case 0: return .succeed
            case 1: return .waitFor(gates.make())
            default: return .ignoreCancellationUntil(gates.make())
            }
        }
        let ids = ["dev.alpha", "dev.beta"]
        let host = ModuleHost(registry: try ModuleRegistry(ids.map { .scripted(id: $0, name: $0, log: log, script: script, makeStopGate: stopGate, hookScript: hookScript) }), sleep: timer.sleep)
        let events: [AppLifecycleEvent] = [.didEnterBackground, .willEnterForeground, .didReceiveMemoryWarning]
        // Account B has beta disabled, so beta must never be built for B.
        let workspaces = [
            FakeWorkspace(enabled: Set(ids)),
            FakeWorkspace(enabled: ["dev.alpha"], account: AccountContext(workosUserID: "user_02", workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ")),
        ]
        let enabledSets: [Set<String>] = [Set(ids), ["dev.alpha"]]
        let pending = Pending()

        for _ in 0..<40 {
            let workspace = Int(random.next() % 2)
            switch Int(random.next() % 11) {
            case 0, 1: pending.run { await host.start(in: workspaces[workspace]) }
            case 2: pending.run { await host.stopAll() }
            case 3: host.retry(ModuleID(ids[Int(random.next() % 2)]))
            case 4:
                // Aim Retry at a tile that shows a failure, the only state it acts on.
                if let failed = host.tiles.first(where: { if case .failed = $0.health { true } else { false } }) { host.retry(failed.id) }
            case 5: pending.run { await host.reload() }
            case 6:
                // Make this workspace's enabled-list read fail, or recover, so reload has something to do.
                workspaces[workspace].setEnabled(random.next() % 2 == 0 ? nil : enabledSets[workspace])
            case 7:
                if random.next() % 2 == 0 {
                    workspaces[workspace].setFailingStorage(random.next() % 3 == 0 ? [ids[Int(random.next() % 2)]] : [])
                } else {
                    // Settings toggles alpha only, so beta stays disabled for account B.
                    let enable = random.next() % 2 == 0
                    pending.run { try? await host.setEnabled(enable, for: ModuleID("dev.alpha")) }
                }
            case 8: timer.fire()
            case 9:
                let event = events[Int(random.next() % 3)]
                pending.run { await host.deliver(event) }
            default: gates.openRandom(Int(random.next() % 64))
            }
            try await Task.sleep(for: .microseconds(Int(random.next() % 1_500)))
        }
        for (workspace, enabled) in zip(workspaces, enabledSets) {
            workspace.setEnabled(enabled)
            workspace.setFailingStorage([])
        }

        try await settle(until: { pending.isEmpty }, gates: gates, timer: timer)
        pending.run { await host.stopAll() }
        try await settle(until: { pending.isEmpty && ids.allSatisfy { log.live($0) == 0 } }, gates: gates, timer: timer)

        #expect(log.violations.isEmpty, "seed \(seed): \(log.violations)")
        #expect(!log.accounts("dev.beta").contains("user_02"), "seed \(seed): beta is disabled for account B and must never be built for it")
        #expect(host.tiles.isEmpty, "seed \(seed)")
        for id in ids { #expect(log.live(id) == 0, "seed \(seed): \(id) still has \(log.live(id)) live instance(s)") }
        // Every run is closed after the final stopAll, so no capability may survive it.
        if let context = ids.lazy.compactMap({ log.context($0) }).first {
            await #expect(throws: CapabilityError.unavailable(Echo.id), "seed \(seed)") { try await context.capabilities.perform(Echo.self, input: "") }
        }
        return ids.reduce(0) { $0 + log.hooks($1) }
    }

    /// Opens every gate and fires every timer until `done`, so no scripted module stays stuck forever.
    private func settle(until done: () -> Bool, gates: Gates, timer: ManualTimer) async throws {
        for _ in 0..<2_000 {
            if done() { return }
            gates.openAll()
            timer.fire()
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Host never settled")
    }
}
