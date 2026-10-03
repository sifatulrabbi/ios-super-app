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
/// ```
///
/// A module has at most one open session (see `ModuleSession`), so this holds one model. A different session ID means
/// the old session was closed, in Recents say, and a new one opened: the old model is let go and a fresh one is made, so
/// a closed session's state never comes back. The shell doesn't tell a module when its session closes, though, so a
/// closed session's model stays in memory until the module's screen is next opened or the module stops. A module whose
/// model holds a lot (web views, say) will need a session-closed signal from the shell to let go sooner. When modules
/// may have several open sessions, this becomes one model per open session.
/// `willDrop`, when given, hears about every model let go, whether a new session replaced it or `drop()` let it go, so
/// the model can save what it holds (Notes writes its draft) or release something heavy (a web view). On a replace it
/// runs in a task of its own, since `model(for:)` can't wait; `drop()` waits for those tasks and for its own call.
@MainActor public final class SessionScreenModel<Model: AnyObject> {
    private let make: @MainActor (_ sessionID: String) -> Model
    private let willDrop: (@MainActor (Model) async -> Void)?
    private var held: (sessionID: String, model: Model)?
    /// `willDrop` calls for replaced models that may still be running.
    private var retiring: [Task<Void, Never>] = []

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
        if let old = held?.model, let willDrop {
            retiring.append(Task { await willDrop(old) })
        }
        let model = make(session.id)
        held = (session.id, model)
        return model
    }

    /// The open session's model, if its screen was built in this run. For a lifecycle hook that saves a draft, say.
    public var current: Model? { held?.model }

    /// Lets the model go, after `willDrop` has run for it and for every model replaced earlier. Call it from `stop()`, so
    /// nothing the screen held (a web view, a draft) outlives the run. Safe to repeat.
    public func drop() async {
        let model = held?.model
        held = nil
        let pending = retiring
        retiring = []
        for task in pending { await task.value }
        if let model, let willDrop { await willDrop(model) }
    }
}
