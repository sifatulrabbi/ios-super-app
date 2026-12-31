import Foundation

/// The one way the screen models read and write the tabs file, one per module instance, so every model the instance makes
/// (a new one after a Recents close, say) goes through the same writer. Not to be confused with the WebKit data store
/// (`BrowserStoreID`), which holds the account's cookies.
///
/// - **Newest snapshot wins.** A model hands in the whole tab list on every change. One task writes at a time; while it
///   writes, a newer snapshot replaces any older one still waiting, so a burst of changes (a URL, then a title) is one or
///   two writes, with no timer, and writes keep their order.
/// - **A load waits for the writes already handed in**, so a model made right after another one closed reads what the
///   closed one saved.
/// - **One owner.** `load()` makes the loading model the only owner; a snapshot from any other model is dropped. On a
///   session change the old model's `willDrop` runs later, in its own task, while its pages are still live; a title
///   arriving on one of them then would otherwise write the old tab list over the new model's (a tab just opened in the
///   new model would vanish). Snapshots the old model handed in before the new load are already waiting, and the load
///   waits for them, so nothing it saved is lost. A load that fails leaves no owner, so nothing is saved over a file
///   that couldn't be read.
/// - A save that fails is reported (by the error's type) and kept: the next flush (the trip to the background or back, a
///   load, `willDrop`) writes it again, once, unless a newer list came in first. The app now runs while the device is locked
///   when a page plays (ISA-90), and `.complete` data protection fails every write then, so the next change may never
///   come. A save after `stop()` closed the file is dropped without a report.
@MainActor final class BrowserTabWriter {
    /// Which model may save. Only `load()` makes one.
    struct Owner: Equatable, Sendable { fileprivate let value: Int }

    private let repository: any BrowserTabRepository
    private let reportSaveFailure: @Sendable (any Error) -> Void
    private var owner: Owner?
    private var nextOwner = 0
    private var pending: SavedTabs?
    /// The last list whose save failed, for the next flush; cleared by a newer list.
    private var failed: SavedTabs?
    private var writing: Task<Void, Never>?

    /// Nonisolated, so the module's nonisolated `init` can build it; it touches nothing until it is used.
    nonisolated init(repository: any BrowserTabRepository, reportSaveFailure: @escaping @Sendable (any Error) -> Void = { _ in }) {
        self.repository = repository
        self.reportSaveFailure = reportSaveFailure
    }

    /// The error's type name only: its description could hold a path or an address.
    nonisolated static func saveFailureMessage(_ error: any Error) -> String {
        "Browser could not save its tabs: \(type(of: error))"
    }

    /// Makes the caller the only owner, waits for every save already handed in, then reads the tabs.
    func load() async throws -> (tabs: SavedTabs, owner: Owner) {
        let token = Owner(value: nextOwner)
        nextOwner += 1
        owner = token
        await flush()
        do {
            return (try await repository.load(), token)
        } catch {
            if owner == token { owner = nil }
            throw error
        }
    }

    /// The tabs as saved, after every save already handed in, for a caller that only looks: no owner changes.
    func savedTabs() async throws -> SavedTabs {
        await flush()
        return try await repository.load()
    }

    /// Whether `owner` is the model that loaded last.
    func isOwner(_ owner: Owner) -> Bool { owner == self.owner }

    /// Hands in the whole tab list. Dropped unless `owner` is the model that loaded last.
    func save(_ tabs: SavedTabs, from owner: Owner) {
        guard owner == self.owner else { return }
        pending = tabs
        failed = nil
        startWriting()
    }

    /// Writes again the last list whose save failed, then returns once every snapshot handed in so far is written (or
    /// failed). It keeps waiting even when the calling task is cancelled (a stop cancels a lifecycle hook): each write is
    /// one small transaction, and a caller that returned early would let the stop close the file under it.
    func flush() async {
        if pending == nil, let failed {
            self.failed = nil
            pending = failed
            startWriting()
        }
        while let writing { await writing.value }
    }

    private func startWriting() {
        guard writing == nil else { return }
        writing = Task { await self.writePending() }
    }

    private func writePending() async {
        while let next = pending {
            pending = nil
            do {
                try await repository.save(next)
            } catch BrowserTabRepositoryError.closed {
                // `stop()` closed the file: nothing is wrong, and nothing more can be saved in this run.
            } catch {
                reportSaveFailure(error)
                if pending == nil { failed = next }
            }
        }
        writing = nil
    }
}
