/// Hands out one `Generation` per operation. Starting a new operation makes every earlier one stale, so each await in
/// an operation is followed by an `isCurrent` check before it changes anything.
@MainActor final class Generations {
    fileprivate var latest = 0

    /// Starts a new operation; every earlier generation stops being current.
    func next() -> Generation {
        latest += 1
        return Generation(number: latest, source: self)
    }

    /// The latest operation, without starting a new one.
    var current: Generation { Generation(number: latest, source: self) }
}

/// One operation's ticket: `isCurrent` until a newer operation starts.
nonisolated struct Generation: Equatable {
    fileprivate let number: Int
    fileprivate let source: Generations

    @MainActor var isCurrent: Bool { source.latest == number }

    static func == (lhs: Generation, rhs: Generation) -> Bool {
        lhs.number == rhs.number && lhs.source === rhs.source
    }
}
