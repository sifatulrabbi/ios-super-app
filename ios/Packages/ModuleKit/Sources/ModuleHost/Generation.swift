/// Hands out one `Generation` per operation. Starting a new operation makes every earlier one stale, so each await in
/// an operation is followed by an `isCurrent` check before it changes anything. It lives here, not in the app, so the
/// host's own late-result checks (module lanes, the Notification Center) use the same token as the app's coordinators.
@MainActor public final class Generations {
    fileprivate var latest = 0

    public init() {}

    /// Starts a new operation; every earlier generation stops being current.
    public func next() -> Generation {
        latest += 1
        return Generation(number: latest, source: self)
    }

    /// The latest operation, without starting a new one.
    public var current: Generation { Generation(number: latest, source: self) }
}

/// One operation's ticket: `isCurrent` until a newer operation starts.
public struct Generation: Equatable, Sendable {
    fileprivate let number: Int
    fileprivate let source: Generations

    @MainActor public var isCurrent: Bool { source.latest == number }

    public static func == (lhs: Generation, rhs: Generation) -> Bool {
        lhs.number == rhs.number && lhs.source === rhs.source
    }
}
