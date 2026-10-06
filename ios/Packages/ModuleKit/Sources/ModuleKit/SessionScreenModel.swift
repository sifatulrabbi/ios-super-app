import Foundation

/// Holds a module's screen model for its open session, inside the module instance, so the screen's state outlives its
/// views. The shell builds a module's screen again whenever it takes the shell off screen, which every PIN lock does, and
/// SwiftUI then starts every `@State` in that screen over. The instance survives a lock; this holder keeps the model
/// with it.
///
/// Keep one as a `let` on the module, built in `init`, ask it for the model in `makeRootView`, and drop it in `stop()`:
///
/// ```swift
/// let screen: SessionScreenModel<NotesScreenModel>
///
/// public init(context: ModuleContext) {
///     let store = NotesStore(directory: context.storage.rootURL)
///     screen = SessionScreenModel { _ in NotesScreenModel(store: store) }
/// }
///
/// @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
///     AnyView(NotesView(model: screen.model(for: session)))
/// }
///
/// public func stop() async { await screen.drop() }
///
/// // ShellModuleLifecycle
/// public func sessionDidClose(_ sessionID: String) async { await screen.close(sessionID: sessionID) }
/// ```
///
/// A module has at most one open session (see `ModuleSession`), so this holds one model. A different session ID means
/// the old session was closed, in Recents say, and a new one opened: the old model is let go and a fresh one is made, so
/// a closed session's state never comes back. To let a closed session's model go as soon as the shell closes it, rather
/// than on the next screen or the stop, adopt `ShellModuleLifecycle.sessionDidClose(_:)` and call `close(sessionID:)`
/// there. It stays one model per module session: a module that shows several things at once keeps them inside that one
/// model (the Browser's tabs are all in its `BrowserScreenModel`), and the shell never hears about them.
/// `willDrop`, when given, hears about every model let go, whether a new session replaced it, `close(sessionID:)` let it
/// go, or `drop()` did, so the model can save what it holds (Notes writes its draft) or release something heavy (a web
/// view). It runs once per model, in a task of its own on a replace (`model(for:)` can't wait) and on a close; `drop()`
/// waits for those tasks and for its own call. A finished task is let go as soon as its `willDrop` returns.
@MainActor public final class SessionScreenModel<Model: AnyObject> {
    private let make: @MainActor (_ sessionID: String) -> Model
    private let willDrop: (@MainActor (Model) async -> Void)?
    private var held: (sessionID: String, model: Model)?
    /// `willDrop` calls for replaced or closed models that are still running. Each removes its own entry when it ends.
    private var retiring: [Int: Task<Void, Never>] = [:]
    private var nextRetiringKey = 0

    /// Builds nothing yet, so a module can make it in its nonisolated `init`. `make` gets the session's ID and runs on
    /// the main actor the first time that session's screen is built; keep it as cheap as `makeRootView`. It gets no
    /// destination on purpose: a destination belongs to one opening of the screen, and the model serves them all.
    public nonisolated init(make: @escaping @MainActor (_ sessionID: String) -> Model, willDrop: (@MainActor (Model) async -> Void)? = nil) {
        self.make = make
        self.willDrop = willDrop
    }

    /// The session's model: the one already held for it, or a new one that replaces any other session's.
    public func model(for session: ModuleSession) -> Model {
        if let held, held.sessionID == session.id { return held.model }
        if let old = held?.model { retire(old) }
        let model = make(session.id)
        held = (session.id, model)
        return model
    }

    /// Lets the model of `sessionID` go now, after its `willDrop`, when the shell says that session closed. Call it from
    /// `ShellModuleLifecycle.sessionDidClose(_:)`. Any other ID (a session never opened in this run, or one a newer
    /// session already replaced) is a no-op, so it is safe to repeat. `willDrop` runs in a task of its own, so a caller
    /// cancelled partway (a stop cancels the hook) doesn't cut a save short, and `drop()` waits for it.
    public func close(sessionID: String) async {
        guard let held, held.sessionID == sessionID else { return }
        self.held = nil
        await retire(held.model)?.value
    }

    /// Starts `willDrop` for a model let go before `drop()`, in a task of its own that `drop()` waits for. The task runs
    /// on the main actor, so its entry is in `retiring` before it starts, and it removes the entry as soon as `willDrop`
    /// returns: a long run with many session changes keeps no finished tasks. Returns nil when there is no `willDrop`.
    @discardableResult
    private func retire(_ model: Model) -> Task<Void, Never>? {
        guard let willDrop else { return nil }
        let key = nextRetiringKey
        nextRetiringKey += 1
        let task = Task {
            await willDrop(model)
            self.retiring[key] = nil
        }
        retiring[key] = task
        return task
    }

    /// How many `willDrop` tasks are kept for `drop()` to wait for. For tests.
    var retiringCount: Int { retiring.count }

    /// The open session's model, if its screen was built in this run. For a lifecycle hook that saves a draft, say.
    public var current: Model? { held?.model }

    /// Lets the model go, after `willDrop` has run for it and for every model replaced earlier. Call it from `stop()`, so
    /// nothing the screen held (a web view, a draft) outlives the run. Safe to repeat.
    public func drop() async {
        let model = held?.model
        held = nil
        let pending = Array(retiring.values)
        for task in pending { await task.value }
        if let model, let willDrop { await willDrop(model) }
    }
}
