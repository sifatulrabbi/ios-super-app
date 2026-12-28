import Foundation
import ModuleKit
import WebKit

/// WebKit's list of identified stores and their removal, behind a protocol so the cleanup's retries are tested with a fake.
protocol BrowserStoreDirectory: Sendable {
    func identifiers() async -> Set<UUID>
    func remove(_ id: UUID) async throws
}

/// The real directory. WebKit's completion handlers run on the main actor, so both calls are made from it.
struct WebKitBrowserStores: BrowserStoreDirectory {
    @MainActor func identifiers() async -> Set<UUID> {
        Self.startWebKit()
        return Set(await WKWebsiteDataStore.allDataStoreIdentifiers)
    }

    @MainActor func remove(_ id: UUID) async throws {
        Self.startWebKit()
        try await WKWebsiteDataStore.remove(forIdentifier: id)
    }

    /// WebKit's two static store calls don't start WebKit themselves: they hand their result back through WebKit's main
    /// run loop, which only exists once some WebKit object has been made in the process. In a process that never made
    /// one (an account erase from the picker, where the Browser was never opened), the handoff dereferences a null
    /// run loop and the app crashes with SIGSEGV on WebKit's `WebsiteDataStoreIO` queue. Making a configuration (then
    /// dropping it) starts WebKit without opening any account's store or a web view. Tested by `BrowserStoreColdStartTests`.
    @MainActor private static func startWebKit() {
        _ = WKWebViewConfiguration()
    }
}

public enum BrowserCleanupError: Error, Equatable, Sendable {
    /// The store was still there after the last try; something still holds it. Carries no data.
    case storeStillInUse
}

/// Removes an account's two Browser stores (regular and VPN), for Clear Data and the account erase. "No such store" is success, judged from
/// WebKit's list of stores rather than its error (an unknown-error code with only a description). WebKit refuses to
/// remove a store a `WKWebView` still holds, and a released one can take a moment to let go, so a failed removal is
/// tried again after a short wait: six tries in about 4 s, far inside the shell's 30 s limit. Cancellation (the shell's
/// limit) ends the run at once; the next Clear Data or erase finishes the job.
///
/// Known limit: cancellation is checked only between WebKit calls. `allDataStoreIdentifiers` and
/// `remove(forIdentifier:)` can't be cancelled, so if WebKit never answers one, the run (and the module's lane) stays busy
/// past the shell's limit until WebKit answers. Nothing here can end such a call.
struct BrowserStoreCleanup: Sendable {
    static let retryDelays: [Duration] = [.milliseconds(100), .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2)]

    let stores: any BrowserStoreDirectory
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    func run(for account: AccountContext) async throws {
        let ids = [try BrowserStoreID.uuid(forWorkspaceID: account.workspaceID), try BrowserStoreID.uuid(forWorkspaceID: account.workspaceID, vpn: true)]
        // One that can't be removed doesn't keep the other.
        var failure: BrowserCleanupError?
        for id in ids {
            do { try await remove(id) } catch let error as BrowserCleanupError { failure = error }
        }
        if let failure { throw failure }
    }

    private func remove(_ id: UUID) async throws {
        for attempt in 0...Self.retryDelays.count {
            if attempt > 0 { try await sleep(Self.retryDelays[attempt - 1]) }
            try Task.checkCancellation()
            guard await stores.identifiers().contains(id) else { return }
            do {
                try await stores.remove(id)
                return
            } catch {
                continue
            }
        }
        guard await stores.identifiers().contains(id) else { return }
        throw BrowserCleanupError.storeStillInUse
    }
}
