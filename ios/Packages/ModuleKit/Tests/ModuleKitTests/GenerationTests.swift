import Testing
import ModuleHost

/// The token every late-result check uses: the app's coordinators, module lanes, and the Notification Center.
@Suite(.timeLimit(.minutes(1))) @MainActor struct GenerationTests {
    @Test func startingANewOperationMakesEveryEarlierOneStale() {
        let generations = Generations()
        let first = generations.next()
        #expect(first.isCurrent)

        let second = generations.next()
        #expect(!first.isCurrent)
        #expect(second.isCurrent)
    }

    @Test func readingTheCurrentOperationStartsNoNewOne() {
        let generations = Generations()
        let operation = generations.next()

        let current = generations.current
        #expect(current == operation)
        #expect(operation.isCurrent, "Reading `current` must not make the running operation stale")
    }

    @Test func aFreshSourceIsCurrentBeforeAnyOperationStarts() {
        let generations = Generations()
        let before = generations.current
        #expect(before.isCurrent)

        _ = generations.next()
        #expect(!before.isCurrent)
    }

    @Test func tokensFromDifferentSourcesAreNeverEqual() {
        #expect(Generations().next() != Generations().next())
    }
}
