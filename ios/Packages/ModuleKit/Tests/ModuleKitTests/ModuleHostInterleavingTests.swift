import Foundation
import Synchronization
import Testing
import ModuleKit
import ModuleHost

/// Small deterministic generator, so a failing seed replays exactly.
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
        for seed in 0..<150 {
            try await run(seed: seed)
        }
    }

    private func run(seed: Int) async throws {
        var random = SplitMix64(seed: UInt64(seed))
        let log = ModuleLog()
        let timer = ManualTimer()
        let gates = Gates()
        let scriptSeeds = Mutex(SplitMix64(seed: UInt64(seed) &+ 1_000_003))
        let script: @Sendable () -> StartScript = {
            switch scriptSeeds.withLock({ Int($0.next() % 4) }) {
            case 0: return .succeed
            case 1: return .fail
            case 2: return .waitFor(gates.make())
            default: return .ignoreCancellationUntil(gates.make())
            }
        }
        let ids = ["dev.alpha", "dev.beta"]
        let host = ModuleHost(registry: try ModuleRegistry(ids.map { .scripted(id: $0, name: $0, log: log, script: script) }), sleep: timer.sleep)
        let workspaces = [FakeWorkspace(enabled: Set(ids)), FakeWorkspace(enabled: Set(ids), account: AccountContext(workosUserID: "user_02", workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ"))]
        let pending = Pending()

        for _ in 0..<30 {
            switch Int(random.next() % 7) {
            case 0, 1:
                let workspace = workspaces[Int(random.next() % 2)]
                pending.run { await host.start(in: workspace) }
            case 2: pending.run { await host.stopAll() }
            case 3: host.retry(ModuleID(ids[Int(random.next() % 2)]))
            case 4: pending.run { await host.reload() }
            case 5: timer.fire()
            default: gates.openRandom(Int(random.next() % 64))
            }
            try await Task.sleep(for: .microseconds(Int(random.next() % 1_500)))
        }

        try await settle(until: { pending.isEmpty }, gates: gates, timer: timer)
        pending.run { await host.stopAll() }
        try await settle(until: { pending.isEmpty && ids.allSatisfy { log.live($0) == 0 } }, gates: gates, timer: timer)

        #expect(log.violations.isEmpty, "seed \(seed): \(log.violations)")
        #expect(host.tiles.isEmpty, "seed \(seed)")
        for id in ids { #expect(log.live(id) == 0, "seed \(seed): \(id) still has \(log.live(id)) live instance(s)") }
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
