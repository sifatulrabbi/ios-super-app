import Testing
@testable import ModuleKit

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

    // MARK: close(sessionID:) (ISA-84)

    /// The shell said the session closed (Recents): its model is let go now, after `willDrop`, not on the next open.
    @Test(.timeLimit(.minutes(1))) func closeLetsThatSessionsModelGoAfterWillDrop() async {
        var told: [String] = []
        let screen = SessionScreenModel(make: { Model(sessionID: $0) }, willDrop: { model in
            await Task.yield()
            told.append("\(model.sessionID):\(model.draft)")
        })
        weak var closed: Model?
        do {
            let model = screen.model(for: ModuleSession(id: "s1"))
            model.draft = "unsaved"
            closed = model
        }

        await screen.close(sessionID: "s1")

        #expect(told == ["s1:unsaved"], "willDrop has finished when close returns")
        #expect(screen.current == nil)
        #expect(closed == nil, "Nothing else holds the closed session's model")
        #expect(screen.model(for: ModuleSession(id: "s2")).draft == "", "The next session starts fresh")
    }

    /// A close for a session this holder has no model for (never opened in this run, or already replaced) is a no-op.
    @Test(.timeLimit(.minutes(1))) func closeOfAnotherSessionChangesNothing() async {
        var told: [String] = []
        let screen = SessionScreenModel(make: { Model(sessionID: $0) }, willDrop: { told.append($0.sessionID) })
        await screen.close(sessionID: "never-built")
        let open = screen.model(for: ModuleSession(id: "s2"))

        await screen.close(sessionID: "s1")

        #expect(screen.current === open)
        #expect(told.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func closeIsSafeToRepeat() async {
        var told = 0
        let screen = SessionScreenModel(make: { Model(sessionID: $0) }, willDrop: { _ in told += 1 })
        _ = screen.model(for: ModuleSession(id: "s1"))

        await screen.close(sessionID: "s1")
        await screen.close(sessionID: "s1")
        await screen.drop()

        #expect(told == 1, "One model, one willDrop, whichever call let it go")
    }

    /// A holder whose `willDrop` records each model and waits for `gate`, so a test can hold a close's `willDrop` open.
    private func heldScreen(_ record: Record, gate: Gate) -> SessionScreenModel<Model> {
        SessionScreenModel(make: { Model(sessionID: $0) }, willDrop: { model in
            record.began.append(model.sessionID)
            await gate.waitIgnoringCancellation()
            record.willDropSawCancellation = record.willDropSawCancellation || Task.isCancelled
            record.told.append(model.sessionID)
        })
    }

    /// A `stop()` that comes while a close's `willDrop` still runs (the shell cancelled the hook and stopped the module)
    /// waits for it, so nothing the model held outlives the run. `drop()` has started and is suspended before the
    /// `willDrop` is let go: without its wait on the close's task, it would already have returned.
    @Test(.timeLimit(.minutes(1))) func dropWaitsForACloseWhoseWillDropIsStillRunning() async {
        let gate = Gate()
        let record = Record()
        let screen = heldScreen(record, gate: gate)
        _ = screen.model(for: ModuleSession(id: "s1"))
        let closing = Task { await screen.close(sessionID: "s1") }
        await eventually { record.began == ["s1"] }

        let dropping = Task {
            record.dropStarted = true
            await screen.drop()
            record.dropReturned = true
        }
        // The dropping task ran up to its first suspension: drop() is waiting, or (if it didn't wait) already returned.
        await eventually { record.dropStarted }
        #expect(!record.dropReturned, "drop() is still waiting for the close's willDrop")

        gate.open()
        await dropping.value
        await closing.value
        #expect(record.dropReturned)
        #expect(record.told == ["s1"])
    }

    /// The hook calling `close` can be cancelled partway (a stop cancels it); the save in `willDrop` still runs to the end.
    @Test(.timeLimit(.minutes(1))) func aCancelledCloseStillFinishesItsWillDrop() async {
        let gate = Gate()
        let record = Record()
        let screen = heldScreen(record, gate: gate)
        _ = screen.model(for: ModuleSession(id: "s1"))
        let closing = Task { await screen.close(sessionID: "s1") }
        await eventually { record.began == ["s1"] }

        closing.cancel()
        gate.open()
        await closing.value

        #expect(record.told == ["s1"])
        #expect(!record.willDropSawCancellation)
    }

    /// The user reopens the module (a new session) while the closed session's `willDrop` is still running: the closed
    /// model is told once, and the new session gets a fresh model.
    @Test(.timeLimit(.minutes(1))) func reopeningWhileACloseIsStillRunningMakesAFreshModelAndTellsTheClosedOneOnce() async {
        let gate = Gate()
        let record = Record()
        let screen = heldScreen(record, gate: gate)
        let closed = screen.model(for: ModuleSession(id: "s1"))
        closed.draft = "closing"
        let closing = Task { await screen.close(sessionID: "s1") }
        await eventually { record.began == ["s1"] }

        let reopened = screen.model(for: ModuleSession(id: "s2"))

        #expect(reopened !== closed)
        #expect(reopened.sessionID == "s2")
        #expect(reopened.draft == "")
        #expect(screen.current === reopened)
        gate.open()
        await closing.value
        #expect(record.told == ["s1"], "The closed model's willDrop ran once; the open one's hasn't")
        await screen.drop()
        #expect(record.told == ["s1", "s2"])
    }

    // MARK: Finished willDrop tasks are let go (ISA-75)

    /// A replaced model's `willDrop` task removes itself once it ends, so a long run with many session changes doesn't
    /// keep a finished task for each until `drop()`. `willDrop` ends by resuming the test; the task removes its entry in
    /// the same main-actor job, before the test can run again.
    @Test(.timeLimit(.minutes(1))) func aReplacedModelsFinishedWillDropIsLetGo() async {
        var finished: CheckedContinuation<Void, Never>?
        let screen = SessionScreenModel(make: { Model(sessionID: $0) }, willDrop: { _ in finished?.resume(); finished = nil })
        _ = screen.model(for: ModuleSession(id: "s1"))

        await withCheckedContinuation { continuation in
            finished = continuation
            _ = screen.model(for: ModuleSession(id: "s2"))
        }

        #expect(screen.retiringCount == 0)
        await screen.drop()
    }

    @Test(.timeLimit(.minutes(1))) func aClosedModelsFinishedWillDropIsLetGo() async {
        let screen = SessionScreenModel(make: { Model(sessionID: $0) }, willDrop: { _ in await Task.yield() })
        _ = screen.model(for: ModuleSession(id: "s1"))

        await screen.close(sessionID: "s1")

        #expect(screen.retiringCount == 0)
    }

    /// Letting finished tasks go must not stop `drop()` waiting for one still running from a replace.
    @Test(.timeLimit(.minutes(1))) func dropStillWaitsForAReplacedModelsWillDropThatIsRunning() async {
        let gate = Gate()
        let record = Record()
        let screen = heldScreen(record, gate: gate)
        _ = screen.model(for: ModuleSession(id: "s1"))
        _ = screen.model(for: ModuleSession(id: "s2"))
        await eventually { record.began == ["s1"] }
        #expect(screen.retiringCount == 1)

        let dropping = Task {
            record.dropStarted = true
            await screen.drop()
            record.dropReturned = true
        }
        await eventually { record.dropStarted }
        #expect(!record.dropReturned, "drop() is still waiting for the replaced model's willDrop")

        gate.open()
        await dropping.value
        #expect(record.told.sorted() == ["s1", "s2"])
        #expect(screen.retiringCount == 0)
    }

    @MainActor final class Record {
        var began: [String] = []
        var willDropSawCancellation = false
        var told: [String] = []
        var dropStarted = false
        var dropReturned = false
    }

    /// A module makes its holder in its nonisolated `init` and drops it from its nonisolated `stop()`.
    @Test(.timeLimit(.minutes(1))) func canBeMadeAndDroppedOffTheMainActor() async {
        let screen = await Task.detached { SessionScreenModel { Model(sessionID: $0) } }.value
        _ = screen.model(for: ModuleSession(id: "s1"))

        await Task.detached { await screen.drop() }.value

        #expect(screen.current == nil)
    }
}
