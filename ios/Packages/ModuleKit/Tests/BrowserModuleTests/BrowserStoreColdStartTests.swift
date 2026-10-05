import Foundation
import Testing
import ModuleKit
@testable import BrowserModule

/// The real WebKit store calls in a fresh process that has never made a WebKit object, as on an account erase from the
/// picker: the account isn't open, so no Browser page or store exists before the cleanup runs. WebKit then crashed
/// with SIGSEGV (a null main run loop) until `WebKitBrowserStores` started WebKit first. Each test runs in its own child
/// process (an exit test), because once anything in the test process has started WebKit the bug can't show.
struct BrowserStoreColdStartTests {
    @Test(.timeLimit(.minutes(1))) func theCleanupRunsInAProcessThatNeverStartedWebKit() async {
        await #expect(processExitsWith: .success) {
            let account = AccountContext(workosUserID: "user_01", workspaceID: BrowserStoreIDTests.workspaceA)
            try await BrowserModule.cleanupExternalData(account)
        }
    }

    /// The cleanup only removes a store that's listed, so the removal gets its own cold check. The random store doesn't
    /// exist, so WebKit's error is expected and ignored; only the exit status matters.
    @Test(.timeLimit(.minutes(1))) func removingAStoreRunsInAProcessThatNeverStartedWebKit() async {
        await #expect(processExitsWith: .success) {
            try? await WebKitBrowserStores().remove(UUID())
        }
    }
}
