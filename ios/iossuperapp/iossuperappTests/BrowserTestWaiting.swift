import Foundation

/// Waits until `condition` holds, checking it on the main actor every 50 ms, for up to `limit`. For the Browser's simulator
/// tests: WebKit and the shell report progress as state (a page's address, a model's tabs), not as an event a test can
/// await. Returns whether the condition held.
@MainActor func browserWait(upTo limit: Duration = .seconds(20), until condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}
