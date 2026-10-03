import Testing
import ModuleKit

/// ISA-67: the holder that keeps a module's screen model in the instance, so building the screen again keeps its state.
@MainActor struct SessionScreenModelTests {
    final class Model {
        let sessionID: String
        var draft = ""
        init(sessionID: String) { self.sessionID = sessionID }
    }

    @Test func buildsNothingUntilAScreenAsks() {
        var made = 0
        let screen = SessionScreenModel { sessionID in made += 1; return Model(sessionID: sessionID) }

        #expect(screen.current == nil)
        #expect(made == 0)
    }

    /// The shell builds the screen again after every lock, and opens it again from Home or a notification with a new
    /// destination: the same session gets the same model each time.
    @Test func theSameSessionGetsTheSameModelWhateverItsDestination() {
        var made = 0
        let screen = SessionScreenModel { sessionID in made += 1; return Model(sessionID: sessionID) }
        let first = screen.model(for: ModuleSession(id: "s1"))
        first.draft = "kept"

        let again = screen.model(for: ModuleSession(id: "s1"))
        let fromNotification = screen.model(for: ModuleSession(id: "s1", destination: "count"))

        #expect(again === first)
        #expect(fromNotification === first)
        #expect(first.draft == "kept")
        #expect(made == 1)
        #expect(screen.current === first)
    }

    /// A module has one open session, so a new session ID means the old one was closed: its state never comes back.
    @Test func aNewSessionGetsAFreshModelAndTheClosedOnesIsLetGo() {
        let screen = SessionScreenModel { Model(sessionID: $0) }
        weak var closed: Model?
        do {
            let first = screen.model(for: ModuleSession(id: "s1"))
            first.draft = "old"
            closed = first
        }

        let next = screen.model(for: ModuleSession(id: "s2"))

        #expect(next.sessionID == "s2")
        #expect(next.draft == "")
        #expect(closed == nil, "Nothing else holds the closed session's model")
        #expect(screen.model(for: ModuleSession(id: "s1")) !== next)
    }

    @Test(.timeLimit(.minutes(1))) func dropLetsTheModelGoAndTheNextScreenStartsOver() async {
        let screen = SessionScreenModel { Model(sessionID: $0) }
        weak var dropped: Model?
        do {
            let first = screen.model(for: ModuleSession(id: "s1"))
            first.draft = "gone"
            dropped = first
        }

        await screen.drop()
        await screen.drop()

        #expect(screen.current == nil)
        #expect(dropped == nil)
        #expect(screen.model(for: ModuleSession(id: "s1")).draft == "")
    }

    /// ISA-69 review: a model let go on a session change gets `willDrop` too, so it can save what it holds (Notes' draft)
    /// or release something heavy (the Browser's web view). `drop()` waits for it, and for any replaced model's.
    @Test(.timeLimit(.minutes(1))) func willDropRunsForAReplacedModelAndOnDropAndDropWaitsForBoth() async {
        var told: [String] = []
        let screen = SessionScreenModel(make: { Model(sessionID: $0) }, willDrop: { model in
            await Task.yield()
            told.append("\(model.sessionID):\(model.draft)")
        })
        screen.model(for: ModuleSession(id: "s1")).draft = "first"
        _ = screen.model(for: ModuleSession(id: "s1")) // same session: nothing let go
        screen.model(for: ModuleSession(id: "s2")).draft = "second"

        await screen.drop()

        #expect(told.sorted() == ["s1:first", "s2:second"])
        await screen.drop()
        #expect(told.count == 2, "A repeated drop has nothing left to tell")
    }

    @Test(.timeLimit(.minutes(1))) func willDropIsNotCalledForTheSessionStillOpen() async {
        var told = 0
        let screen = SessionScreenModel(make: { Model(sessionID: $0) }, willDrop: { _ in told += 1 })
        _ = screen.model(for: ModuleSession(id: "s1"))
        _ = screen.model(for: ModuleSession(id: "s1"))
        await Task.yield()
        #expect(told == 0)
    }

    /// A module makes its holder in its nonisolated `init` and drops it from its nonisolated `stop()`.
    @Test(.timeLimit(.minutes(1))) func canBeMadeAndDroppedOffTheMainActor() async {
        let screen = await Task.detached { SessionScreenModel { Model(sessionID: $0) } }.value
        _ = screen.model(for: ModuleSession(id: "s1"))

        await Task.detached { await screen.drop() }.value

        #expect(screen.current == nil)
    }
}
