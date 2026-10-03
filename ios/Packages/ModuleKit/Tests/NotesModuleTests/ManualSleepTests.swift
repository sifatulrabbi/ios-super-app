import Synchronization
import Testing

/// ISA-83: the fake debounce itself. Tests wait for `sleepCount` and then `fire()`, so a counted wait must be one `fire()`
/// can end. Before ISA-83 a wait was counted on entry, before it was stored, and a `fire()` in that gap ended nothing.
/// `beforeWaiting` holds a wait in exactly that gap, so these fail every time against the old order, not only sometimes.
@MainActor struct ManualSleepTests {
    @Test(.timeLimit(.minutes(1))) func aWaitIsCountedOnlyOnceFireCanEndIt() async throws {
        let gate = AsyncGate()
        let sleep = ManualSleep(beforeWaiting: { await gate.pass() })
        let ended = Mutex(false)
        let waiting = Task {
            try await sleep.sleep(.seconds(1))
            ended.withLock { $0 = true }
        }
        #expect(await eventually { gate.arrivals == 1 }, "The wait has begun and is held before it is stored")
        #expect(sleep.sleepCount == 0, "Not counted while fire() can't end it yet")

        gate.open()
        #expect(await eventually { sleep.sleepCount == 1 })
        sleep.fire()

        #expect(await eventually { ended.withLock { $0 } }, "fire() ended the counted wait")
        waiting.cancel()
        #expect(sleep.cancelledCount == 0)
    }

    /// A cancel that lands before the wait is stored still counts, as a wait and as called off, and ends it at once.
    @Test(.timeLimit(.minutes(1))) func aCancelBeforeTheWaitIsStoredCountsAndEndsIt() async throws {
        let gate = AsyncGate()
        let sleep = ManualSleep(beforeWaiting: { await gate.pass() })
        let waiting = Task { try await sleep.sleep(.seconds(1)) }
        #expect(await eventually { gate.arrivals == 1 })

        waiting.cancel()
        gate.open()

        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(sleep.cancelledCount == 1)
        #expect(sleep.sleepCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func fireEndsEveryWaitPending() async throws {
        let sleep = ManualSleep()
        let ended = Mutex(0)
        let first = Task { try await sleep.sleep(.seconds(1)); ended.withLock { $0 += 1 } }
        let second = Task { try await sleep.sleep(.seconds(1)); ended.withLock { $0 += 1 } }
        #expect(await eventually { sleep.sleepCount == 2 })

        sleep.fire()

        #expect(await eventually { ended.withLock { $0 } == 2 }, "Both waits ended")
        first.cancel()
        second.cancel()
        #expect(sleep.cancelledCount == 0, "A fired wait isn't a called-off one")
    }
}

/// Holds each caller of `pass()` until `open()`, and counts who arrived, so a test knows a task reached the gate.
private final class AsyncGate: Sendable {
    private struct State {
        var isOpen = false
        var arrived = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var arrivals: Int { state.withLock { $0.arrived } }

    func pass() async {
        await withCheckedContinuation { continuation in
            let go = state.withLock { state -> Bool in
                state.arrived += 1
                if state.isOpen { return true }
                state.waiting.append(continuation)
                return false
            }
            if go { continuation.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            state.isOpen = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }
}
