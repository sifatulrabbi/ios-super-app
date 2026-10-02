import Foundation

/// Checks that the saved WorkOS session still works while an account's Home is open (ISA-42, V1 spec stories 14-15).
/// It asks the Go API to confirm the session (refreshing once on a 401, never ahead of time) and sorts the answer into
/// three kinds: the session is fine, it ended for good (confirmed online), or nothing can be concluded. Only the second
/// kind changes anything, and it never touches local data; the caller decides what to show. It never changes UI state
/// itself and decides nothing about which screen is open: the caller only asks while Home is open.
@MainActor final class SessionMonitor {
    /// How one check ended, for the account it was asked about.
    enum Result: Equatable {
        /// The server confirmed the session for this same account.
        case confirmed(BootstrapIdentity)
        /// Confirmed online that the session can't be used any more; the person must sign in again.
        case ended(EndReason)
        /// Nothing to act on: offline, a timeout, a server error, a refused request (a 4xx other than 401), a local
        /// Keychain failure, a cancellation, no saved session, or the caller stopped being current meanwhile.
        case unchanged
    }

    enum EndReason: Equatable {
        /// WorkOS refused the refresh token after the server answered 401.
        case refreshRejected
        /// The server answered 401 even to a freshly refreshed token.
        case serverRejected
        /// The server confirmed the session for another WorkOS user than the open account.
        case accountChanged
    }

    /// At most one check per account in this long, counted from when a check that told something (fine or transient) ended.
    nonisolated static let defaultInterval: TimeInterval = 15 * 60

    private let authSession: AuthSession
    private let interval: TimeInterval
    private let now: () -> Date
    /// The check in flight, if any. Only one runs at a time.
    private var inFlight: Task<Result, Never>?
    /// When the last fine or transient check for an account ended, or another bootstrap confirmed it (see
    /// `recordConfirmation`). Another account is always due.
    private var lastCheck: (accountID: String, endedAt: Date)?

    init(authSession: AuthSession, interval: TimeInterval = SessionMonitor.defaultInterval, now: @escaping () -> Date = Date.init) {
        self.authSession = authSession
        self.interval = interval
        self.now = now
    }

    /// Starts a check of the saved session for `accountID`, or returns nil when one is in flight or the last one for this
    /// account ended less than the interval ago. Decided at once, so two calls in the same turn start one check.
    /// `isCurrent` is asked before each step that changes something (as in `AuthSession`); once it is false the check
    /// stops early and ends `.unchanged`, and it doesn't count toward the interval.
    func checkIfDue(accountID: String, isCurrent: @escaping @MainActor () -> Bool) -> Task<Result, Never>? {
        guard inFlight == nil else { return nil }
        if let lastCheck, lastCheck.accountID == accountID, now().timeIntervalSince(lastCheck.endedAt) < interval { return nil }
        let task = Task { [authSession] in
            let outcome = await authSession.confirmSavedSession(isCurrent: { isCurrent() })
            return self.finish(outcome, accountID: accountID, stillCurrent: isCurrent())
        }
        inFlight = task
        return task
    }

    /// Another bootstrap (a sign-in's, a cold launch's) just confirmed the session for `accountID`. It counts as a check,
    /// so the Home that follows doesn't ask the server the same question again.
    func recordConfirmation(accountID: String) {
        lastCheck = (accountID, now())
    }

    private func finish(_ outcome: AuthSession.Outcome, accountID: String, stillCurrent: Bool) -> Result {
        inFlight = nil
        let result = Self.classify(outcome, accountID: accountID)
        // A caller no longer current doesn't count, whatever came back (see `checkIfDue`): its late failure must not
        // replace a confirmation recorded meanwhile for the account now open.
        guard stillCurrent else { return result }
        switch (outcome, result) {
        case (_, .confirmed), (.unavailable, _), (.requestRefused, _), (.cancelled, _):
            lastCheck = (accountID, now())
        default:
            // No session, superseded, or ended: nothing was learned about this account's session worth waiting on.
            break
        }
        return result
    }

    /// The only terminal outcomes are a refused refresh, a server 401 to fresh tokens, and another account confirmed.
    static func classify(_ outcome: AuthSession.Outcome, accountID: String) -> Result {
        switch outcome {
        case let .confirmed(identity):
            identity.accountID == accountID ? .confirmed(identity) : .ended(.accountChanged)
        case .rejected:
            .ended(.refreshRejected)
        case .serverRejected:
            .ended(.serverRejected)
        case .unavailable, .requestRefused, .cancelled, .noSession, .superseded:
            .unchanged
        }
    }
}
