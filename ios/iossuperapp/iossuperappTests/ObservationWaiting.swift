import Observation

/// Waits until `condition`, which reads `@Observable` state, is true: it checks, and if false, sleeps until something it
/// read changes, then checks again. No polling; a test's time limit ends a wait that never comes true.
@MainActor func waitUntilObserved(_ condition: @escaping @MainActor () -> Bool) async {
    while !condition() {
        await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
            // Read and checked on the main actor in one go, so a change can't slip in between the check and the tracking.
            withObservationTracking { _ = condition() } onChange: { Task { @MainActor in resume.resume() } }
        }
    }
}

/// `waitUntilObserved`, giving up at `limit`. Returns whether `condition` came true, so a test that expects a change
/// fails in seconds rather than at its time limit. Each wait ends at the first of a change it read or the deadline.
@MainActor func waitUntilObserved(within limit: Duration, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition(), ContinuousClock.now < deadline {
        await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
            let once = Once(resume)
            withObservationTracking { _ = condition() } onChange: { Task { @MainActor in once.fire() } }
            Task { @MainActor in
                try? await Task.sleep(until: deadline, clock: .continuous)
                once.fire()
            }
        }
    }
    return condition()
}

/// Resumes a continuation the first time it is fired, and ignores the rest.
@MainActor private final class Once {
    private var resume: CheckedContinuation<Void, Never>?
    init(_ resume: CheckedContinuation<Void, Never>) { self.resume = resume }
    func fire() {
        resume?.resume()
        resume = nil
    }
}
