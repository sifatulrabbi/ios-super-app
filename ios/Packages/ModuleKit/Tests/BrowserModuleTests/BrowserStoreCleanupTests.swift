import Foundation
import Synchronization
import Testing
import ModuleKit
@testable import BrowserModule

/// Removing an account's WebKit store, with a scripted stand-in for WebKit. The real removal runs in the app's simulator
/// tests (`BrowserWebKitStoreTests`).
struct BrowserStoreCleanupTests {
    static let account = AccountContext(workosUserID: "user_01", workspaceID: BrowserStoreIDTests.workspaceA)
    static let other = AccountContext(workosUserID: "user_02", workspaceID: BrowserStoreIDTests.workspaceB)
    static var storeID: UUID { try! BrowserStoreID.uuid(forWorkspaceID: account.workspaceID) }
    static var otherID: UUID { try! BrowserStoreID.uuid(forWorkspaceID: other.workspaceID) }

    private func cleanup(_ stores: FakeStoreDirectory, sleeps: SleepRecorder = SleepRecorder()) -> BrowserStoreCleanup {
        BrowserStoreCleanup(stores: stores, sleep: { try await sleeps.sleep($0) })
    }

    @Test(.timeLimit(.minutes(1))) func anAbsentStoreIsSuccessWithoutRemovingAnything() async throws {
        let stores = FakeStoreDirectory(present: [Self.otherID])
        try await cleanup(stores).run(for: Self.account)
        #expect(stores.removeCalls == [])
        #expect(stores.present == [Self.otherID])
    }

    @Test(.timeLimit(.minutes(1))) func removesAPresentStore() async throws {
        let stores = FakeStoreDirectory(present: [Self.storeID])
        let sleeps = SleepRecorder()
        try await cleanup(stores, sleeps: sleeps).run(for: Self.account)
        #expect(stores.removeCalls == [Self.storeID])
        #expect(stores.present.isEmpty)
        #expect(sleeps.slept == [])
    }

    /// The VPN's pages have a store of their own (ISA-92); one that can't be removed doesn't keep the other.
    @Test(.timeLimit(.minutes(1))) func removesTheVPNStoreTooEvenWhenTheRegularOneIsStuck() async throws {
        let vpnID = try BrowserStoreID.uuid(forWorkspaceID: Self.account.workspaceID, vpn: true)
        let both = FakeStoreDirectory(present: [Self.storeID, vpnID, Self.otherID])
        try await cleanup(both).run(for: Self.account)
        #expect(both.present == [Self.otherID])

        let stuck = FakeStoreDirectory(present: [Self.storeID, vpnID], failures: 6)
        await #expect(throws: BrowserCleanupError.storeStillInUse) { try await cleanup(stuck).run(for: Self.account) }
        #expect(stuck.present == [Self.storeID])
    }

    /// WebKit refuses to remove a store a `WKWebView` still holds; a released web view can take a moment to let go of it.
    @Test(.timeLimit(.minutes(1))) func retriesWhileTheStoreIsInUseThenSucceeds() async throws {
        let stores = FakeStoreDirectory(present: [Self.storeID], failures: 2)
        let sleeps = SleepRecorder()
        try await cleanup(stores, sleeps: sleeps).run(for: Self.account)
        #expect(stores.removeCalls == [Self.storeID, Self.storeID, Self.storeID])
        #expect(stores.present.isEmpty)
        #expect(sleeps.slept == [.milliseconds(100), .milliseconds(250)])
    }

    /// "No such store" is success whatever WebKit's error says, so it's judged by the list of stores, not the error.
    @Test(.timeLimit(.minutes(1))) func aStoreGoneAfterAFailedRemoveIsSuccess() async throws {
        let stores = FakeStoreDirectory(present: [Self.storeID], failures: 1, failureRemovesTheStore: true)
        let sleeps = SleepRecorder()
        try await cleanup(stores, sleeps: sleeps).run(for: Self.account)
        #expect(stores.removeCalls == [Self.storeID])
        #expect(sleeps.slept == [.milliseconds(100)])
    }

    @Test(.timeLimit(.minutes(1))) func givesUpWithADataFreeErrorAfterTheLastTry() async throws {
        let stores = FakeStoreDirectory(present: [Self.storeID], failures: .max)
        let sleeps = SleepRecorder()
        await #expect(throws: BrowserCleanupError.storeStillInUse) { try await cleanup(stores, sleeps: sleeps).run(for: Self.account) }
        #expect(stores.removeCalls.count == 6)
        #expect(sleeps.slept == BrowserStoreCleanup.retryDelays)
        #expect(stores.present == [Self.storeID])
    }

    /// Past the shell's limit the cleanup is cancelled; a sleep that sees it ends the run at once, as a failure.
    @Test(.timeLimit(.minutes(1))) func cancellationStopsRetrying() async throws {
        let stores = FakeStoreDirectory(present: [Self.storeID], failures: .max)
        let run = Task {
            try await BrowserStoreCleanup(stores: stores, sleep: { try await Task.sleep(for: $0 * 1_000) }).run(for: Self.account)
        }
        while stores.removeCalls.isEmpty { await Task.yield() }
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(stores.removeCalls.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledRunStartsNothing() async throws {
        let stores = FakeStoreDirectory(present: [Self.storeID])
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await cleanup(stores).run(for: Self.account)
        }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(stores.removeCalls == [])
    }

    /// Every cleanup on an account erase shares the shell's 30 s; the Browser's worst case stays far below it.
    @Test func retriesStayWellUnderTheShellLimit() {
        #expect(BrowserStoreCleanup.retryDelays.reduce(.zero, +) < .seconds(5))
    }

    @Test(.timeLimit(.minutes(1))) func onlyTheAccountsOwnStoreIsTouched() async throws {
        let stores = FakeStoreDirectory(present: [Self.storeID, Self.otherID])
        try await cleanup(stores).run(for: Self.account)
        #expect(stores.present == [Self.otherID])
        #expect(stores.removeCalls == [Self.storeID])
    }

    @Test(.timeLimit(.minutes(1))) func anAccountWithAnInvalidWorkspaceIDFailsWithoutTouchingStores() async throws {
        let stores = FakeStoreDirectory(present: [Self.storeID])
        await #expect(throws: BrowserStoreIDError.invalidWorkspaceID) {
            try await cleanup(stores).run(for: AccountContext(workosUserID: "user_01", workspaceID: "nope"))
        }
        #expect(stores.removeCalls == [])
        #expect(stores.present == [Self.storeID])
    }

    /// It runs again after a failure, on every later Clear Data and on erase: a second run over a removed store is success.
    @Test(.timeLimit(.minutes(1))) func runningAgainAfterSuccessIsSuccess() async throws {
        let stores = FakeStoreDirectory(present: [Self.storeID])
        try await cleanup(stores).run(for: Self.account)
        try await cleanup(stores).run(for: Self.account)
        #expect(stores.removeCalls == [Self.storeID])
    }
}

/// WebKit's list of stores and its removal, scripted: the first `failures` removals throw (and, when
/// `failureRemovesTheStore`, the store is gone anyway).
final class FakeStoreDirectory: BrowserStoreDirectory {
    struct InUse: Error {}
    private struct State {
        var present: Set<UUID>
        var failuresLeft: Int
        var removeCalls: [UUID] = []
    }

    private let state: Mutex<State>
    private let failureRemovesTheStore: Bool

    init(present: Set<UUID>, failures: Int = 0, failureRemovesTheStore: Bool = false) {
        state = Mutex(State(present: present, failuresLeft: failures))
        self.failureRemovesTheStore = failureRemovesTheStore
    }

    var present: Set<UUID> { state.withLock { $0.present } }
    var removeCalls: [UUID] { state.withLock { $0.removeCalls } }

    func identifiers() async -> Set<UUID> { present }

    func remove(_ id: UUID) async throws {
        try state.withLock { state in
            state.removeCalls.append(id)
            if state.failuresLeft > 0 {
                state.failuresLeft -= 1
                if failureRemovesTheStore { state.present.remove(id) }
                throw InUse()
            }
            state.present.remove(id)
        }
    }
}

/// Records each wait instead of waiting, and honors cancellation like `Task.sleep`.
final class SleepRecorder: Sendable {
    private let durations = Mutex<[Duration]>([])
    var slept: [Duration] { durations.withLock { $0 } }
    func sleep(_ duration: Duration) async throws {
        try Task.checkCancellation()
        durations.withLock { $0.append(duration) }
    }
}
