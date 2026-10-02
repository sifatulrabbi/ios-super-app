import Foundation
import ModuleHost
import Observation

// MARK: The port

/// A code the server emailed for Forgot PIN.
nonisolated struct PINRecoveryChallenge: Equatable, Sendable {
    let challengeID: String
    let expiresAt: Date
}

/// Every way a Forgot PIN request can fail, one case per server error code plus the session's own outcomes. Carries
/// nothing the person typed, so logging one can never leak a code.
nonisolated enum PINRecoveryError: Error, Equatable, Sendable {
    /// 422 `recovery_invalid_code`: wrong code; the challenge is still usable until its attempts run out.
    case invalidCode
    /// 410 `recovery_attempts_exhausted`.
    case attemptsExhausted
    /// 410 `recovery_expired`.
    case expired
    /// 404 `recovery_no_challenge`: unknown, already used, or replaced by a newer code.
    case noChallenge
    /// 429 `recovery_rate_limited`; the wait comes from `Retry-After`, nil when it was missing or unreadable.
    case rateLimited(retryAfterSeconds: Int?)
    /// 503 `recovery_email_unavailable`.
    case emailUnavailable
    /// 503 `recovery_delivery_failed`.
    case deliveryFailed
    /// 503 `recovery_unavailable` or `service_unavailable`, any other 5xx, or no answer at all.
    case unavailable
    /// 400 `invalid_request` and any other refused request body.
    case invalidRequest
    /// 403 `installation_not_bound`: the server no longer ties this installation to the account.
    case installationNotBound
    /// No saved session, or WorkOS refused its refresh: the person signs in before Forgot PIN (V1 spec story 23).
    case sessionEnded
    /// The server answered 401 even to a freshly refreshed token.
    case serverRejected
    /// The saved session belongs to another account than the gate's, so nothing is sent and no PIN is replaced.
    case otherAccountSignedIn
}

/// The Go API's Forgot PIN routes. Both throw `PINRecoveryError` (or `CancellationError`).
@MainActor protocol PINRecoveryClient {
    func start(installationID: String) async throws -> PINRecoveryChallenge
    /// Returns once the server reported `verified: true`; the challenge is then used up.
    func verify(installationID: String, challengeID: String, code: String) async throws
}

/// What the coordinator needs to run Forgot PIN.
@MainActor struct PINRecoveryServices {
    let client: any PINRecoveryClient
    let installations: any InstallationStore
}

// MARK: The URLSession adapter

/// Calls `/v1/pin-recovery/*` through `AuthSession.authorizedRequest`, so a 401 refreshes the session once and retries.
/// Never logs the code, the token, or a response body.
@MainActor struct HTTPPINRecoveryClient: PINRecoveryClient {
    typealias Send = (URLRequest) async throws -> (Data, URLResponse)

    private let authSession: AuthSession
    private let apiURL: URL
    private let send: Send

    init(authSession: AuthSession, apiURL: URL, send: @escaping Send = { try await URLSession.shared.data(for: $0) }) {
        self.authSession = authSession
        self.apiURL = apiURL
        self.send = send
    }

    private struct StartBody: Encodable {
        let installationID: String
        enum CodingKeys: String, CodingKey { case installationID = "installation_id" }
    }

    private struct VerifyBody: Encodable {
        let installationID: String
        let challengeID: String
        let code: String
        enum CodingKeys: String, CodingKey { case installationID = "installation_id", challengeID = "challenge_id", code }
    }

    private nonisolated struct StartEnvelope: Decodable {
        struct Started: Decodable {
            let challengeID: String
            let expiresAt: Date
            enum CodingKeys: String, CodingKey { case challengeID = "challenge_id", expiresAt = "expires_at" }
        }
        let data: Started
    }

    private nonisolated struct VerifyEnvelope: Decodable {
        struct Verified: Decodable { let verified: Bool }
        let data: Verified
    }

    private nonisolated struct ErrorEnvelope: Decodable {
        struct Body: Decodable { let code: String }
        let error: Body
    }

    func start(installationID: String) async throws -> PINRecoveryChallenge {
        let data = try await post("v1/pin-recovery/start", StartBody(installationID: installationID.uppercased()))
        return try Self.challenge(from: data)
    }

    func verify(installationID: String, challengeID: String, code: String) async throws {
        let data = try await post("v1/pin-recovery/verify", VerifyBody(installationID: installationID.uppercased(), challengeID: challengeID.uppercased(), code: code))
        try Self.checkVerified(data)
    }

    private func post(_ path: String, _ body: some Encodable) async throws -> Data {
        let payload = try JSONEncoder().encode(body)
        do {
            return try await authSession.authorizedRequest { [apiURL, send] accessToken in
                var request = URLRequest(url: apiURL.appending(path: path))
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
                request.httpBody = payload
                let (data, response) = try await send(request)
                guard let response = response as? HTTPURLResponse else { throw PINRecoveryError.unavailable }
                // AuthSession refreshes once on this and sends the request again.
                if response.statusCode == 401 { throw ServerAuthError.unauthorized }
                guard response.statusCode == 200 else {
                    throw Self.error(status: response.statusCode, body: data, retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
                }
                return data
            }
        } catch {
            throw Self.mapped(error)
        }
    }

    /// The challenge in a 200 body from `start`. The ID is normalized to uppercase, as every ULID is at a boundary.
    nonisolated static func challenge(from data: Data) throws -> PINRecoveryChallenge {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let started = try? decoder.decode(StartEnvelope.self, from: data).data else { throw PINRecoveryError.unavailable }
        return PINRecoveryChallenge(challengeID: started.challengeID.uppercased(), expiresAt: started.expiresAt)
    }

    /// A 200 from `verify` counts only when it says `verified: true`.
    nonisolated static func checkVerified(_ data: Data) throws {
        guard (try? JSONDecoder().decode(VerifyEnvelope.self, from: data).data.verified) == true else { throw PINRecoveryError.unavailable }
    }

    /// The typed error for a non-200, non-401 answer. The error code decides; the status only fills in when the body
    /// has no code this build knows.
    nonisolated static func error(status: Int, body: Data, retryAfter: String?) -> PINRecoveryError {
        let code = (try? JSONDecoder().decode(ErrorEnvelope.self, from: body))?.error.code
        switch code {
        case "recovery_invalid_code": return .invalidCode
        case "recovery_attempts_exhausted": return .attemptsExhausted
        case "recovery_expired": return .expired
        case "recovery_no_challenge": return .noChallenge
        case "recovery_rate_limited": return .rateLimited(retryAfterSeconds: retryAfterSeconds(retryAfter))
        case "recovery_email_unavailable": return .emailUnavailable
        case "recovery_delivery_failed": return .deliveryFailed
        case "recovery_unavailable", "service_unavailable": return .unavailable
        case "invalid_request": return .invalidRequest
        case "installation_not_bound": return .installationNotBound
        default:
            if status == 429 { return .rateLimited(retryAfterSeconds: retryAfterSeconds(retryAfter)) }
            return status >= 500 ? .unavailable : .invalidRequest
        }
    }

    /// `Retry-After` as the server sends it: whole seconds. Anything else (an HTTP date, garbage) is nil.
    nonisolated static func retryAfterSeconds(_ value: String?) -> Int? {
        guard let value, let seconds = Int(value.trimmingCharacters(in: .whitespaces)), seconds >= 0 else { return nil }
        return seconds
    }

    /// The session's own failures become recovery errors; anything left (the network, a Keychain read) is `unavailable`.
    nonisolated static func mapped(_ error: Error) -> Error {
        if error is CancellationError || error is PINRecoveryError { return error }
        if error as? AuthSessionError == .noSession { return PINRecoveryError.sessionEnded }
        switch error as? BootstrapError {
        case .rejected: return PINRecoveryError.sessionEnded
        case .serverRejected: return PINRecoveryError.serverRejected
        default: return PINRecoveryError.unavailable
        }
    }
}

// MARK: The flow

/// Forgot PIN from the PIN gate (V1 spec stories 21-23): ask first, email a code, check it with the server, take a new
/// PIN twice, then hand it to `complete`, which replaces only the local verifier. Holds no navigation of its own: the
/// coordinator shows it while its gate is up and drops it when the gate goes. Cancelling at any step changes nothing on
/// this iPhone.
@MainActor @Observable final class PINRecoveryFlow {
    nonisolated enum Step: Equatable, Sendable {
        /// Where every flow begins: nothing is sent until the person confirms, because the server allows only 3 codes
        /// an hour per account and a stray tap on "Forgot PIN?" must not spend one.
        case confirmSend
        case sending
        case enterCode(message: String?)
        case verifying
        case newPIN(message: String?)
        case confirmPIN(message: String?)
        case saving
        case done
        /// Every failure offers "Send a new code" and Cancel.
        case failed(message: String)
        /// The session ended (or the server no longer knows this iPhone): sign in first, then the gate comes back.
        case signInRequired(message: String)
        /// The new PIN is saved, but the old retry count or lockout is still recorded; only Back to the gate is offered.
        case savedButLocked(message: String)

        /// The error or status this step shows; nil for a step that shows none. Never what was typed.
        var message: String? {
            switch self {
            case let .enterCode(message), let .newPIN(message), let .confirmPIN(message): message
            case let .failed(message), let .signInRequired(message), let .savedButLocked(message): message
            case .confirmSend, .sending, .verifying, .saving, .done: nil
            }
        }
    }

    /// Whom the saved session belongs to, compared with the gate's account.
    nonisolated enum SessionMatch: Equatable, Sendable {
        case matches
        case otherAccount
        /// The binding could not be read, or none is saved. Still refused, but as a passing problem, not another account.
        case unknown

        /// The error that refuses to go on; nil when it matches.
        var refusal: PINRecoveryError? {
            switch self {
            case .matches: nil
            case .otherAccount: .otherAccountSignedIn
            case .unknown: .unavailable
            }
        }
    }

    let accountID: String
    let workspaceID: String
    /// The account email the code goes to, for the confirm step; nil when none is saved.
    let email: String?
    /// Every assignment that carries a message announces it (ISA-59): each follows a send, a submit, or a server answer,
    /// so the same error twice in a row is heard twice.
    private(set) var step: Step = .confirmSend {
        didSet { if let message = step.message { announcer.announce(message) } }
    }
    /// When the current code stops working; nil before one was sent.
    private(set) var codeExpiresAt: Date?

    private let client: any PINRecoveryClient
    private let installations: any InstallationStore
    private let log: DiagnosticLog?
    private let announcer: any Announcer
    private let sessionMatches: () async -> SessionMatch
    private let complete: (PINRecoveryFlow, String) async throws -> Void
    /// Every step that awaits takes one; cancelling or starting another makes the older ones stale.
    private let generations = Generations()
    /// Set by `cancel()` and never cleared: a cancelled flow sends, verifies and saves nothing more.
    private var isCancelled = false
    private var challengeID: String?
    private var hasSentCode = false
    private var firstPIN: String?

    /// `sessionMatches` says whom the saved session belongs to; it is asked before a code is sent.
    /// `log` records a failed save as a typed code only; nil logs nothing. `complete` gets this flow and the confirmed PIN.
    /// `announcer` speaks each step's message to VoiceOver as it appears; nil announces nothing.
    init(accountID: String, workspaceID: String, email: String? = nil, services: PINRecoveryServices, log: DiagnosticLog? = nil, announcer: (any Announcer)? = nil, sessionMatches: @escaping () async -> SessionMatch, complete: @escaping (PINRecoveryFlow, String) async throws -> Void) {
        self.accountID = accountID
        self.workspaceID = workspaceID
        self.email = email
        self.client = services.client
        self.installations = services.installations
        self.log = log
        self.announcer = announcer ?? NoAnnouncer()
        self.sessionMatches = sessionMatches
        self.complete = complete
    }

    /// Sends the first code (the confirm step's Send), or a new one. A new code voids the old one on the server, so only
    /// the newest is kept.
    func sendCode() async {
        guard !isCancelled else { return }
        switch step {
        // A second tap while a send is in flight would spend another of the hourly codes for nothing.
        case .sending, .verifying, .saving, .done, .savedButLocked: return
        default: break
        }
        let operation = generations.next()
        step = .sending
        firstPIN = nil
        do {
            // Defense in depth: a session that now belongs to another account, or whose account can't be told, must not
            // spend this account's codes.
            let match = await sessionMatches()
            guard operation.isCurrent else { return }
            if let refusal = match.refusal { throw refusal }
            let installationID = try await installations.installationID()
            guard operation.isCurrent else { return }
            let challenge = try await client.start(installationID: installationID)
            guard operation.isCurrent else { return }
            challengeID = challenge.challengeID
            codeExpiresAt = challenge.expiresAt
            // Any code after the first, even one following a used-up or expired code, is announced as new.
            step = .enterCode(message: hasSentCode ? "We sent a new code." : nil)
            hasSentCode = true
        } catch {
            guard operation.isCurrent else { return }
            // A refused resend creates nothing on the server, so a code already sent still works.
            if case .rateLimited = error as? PINRecoveryError, challengeID != nil {
                step = .enterCode(message: Self.message(for: error))
            } else {
                show(error)
            }
        }
    }

    func submitCode(_ input: String) async {
        guard !isCancelled, case .enterCode = step, let challengeID else { return }
        let code = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Same shape as a PIN: exactly six ASCII digits. Checked here so a typo never spends one of the five attempts.
        guard PINInput.isValid(code) else {
            step = .enterCode(message: "Enter the six-digit code from the email.")
            return
        }
        let operation = generations.next()
        step = .verifying
        do {
            let installationID = try await installations.installationID()
            guard operation.isCurrent else { return }
            try await client.verify(installationID: installationID, challengeID: challengeID, code: code)
            guard operation.isCurrent else { return }
            self.challengeID = nil
            step = .newPIN(message: nil)
        } catch {
            guard operation.isCurrent else { return }
            if error as? PINRecoveryError == .invalidCode {
                step = .enterCode(message: Self.message(for: error))
            } else {
                switch error as? PINRecoveryError {
                case .attemptsExhausted, .expired, .noChallenge:
                    // This challenge is finished; a rate-limited resend must not lead back to entering its code.
                    self.challengeID = nil
                default:
                    break
                }
                show(error)
            }
        }
    }

    func submitNewPIN(_ pin: String) {
        guard !isCancelled, case .newPIN = step else { return }
        guard PINInput.isValid(pin) else {
            step = .newPIN(message: "Enter exactly six digits.")
            return
        }
        firstPIN = pin
        step = .confirmPIN(message: nil)
    }

    func submitConfirmPIN(_ pin: String) async {
        guard !isCancelled, case .confirmPIN = step, let firstPIN else { return }
        guard PINInput.isValid(pin) else {
            step = .confirmPIN(message: "Enter exactly six digits.")
            return
        }
        guard pin == firstPIN else {
            // Back to the first entry: the mistake may have been in either one.
            self.firstPIN = nil
            step = .newPIN(message: "PINs did not match. Enter a new PIN again.")
            return
        }
        let operation = generations.next()
        step = .saving
        self.firstPIN = nil
        do {
            try await complete(self, pin)
            guard operation.isCurrent else { return }
            step = .done
        } catch {
            // Logged even when the flow was dropped meanwhile; only a typed code and the workspace, nothing typed.
            if error as? LocalSetupError == .pinReplacedRetryStateKept {
                await log?.record(.warning, .setup, DiagnosticLog.Code(LocalSetupError.pinReplacedRetryStateKept), workspaceID: workspaceID)
            } else {
                await log?.record(.error, .setup, .pinRecoverySaveFailed, workspaceID: workspaceID)
            }
            guard operation.isCurrent else { return }
            switch error {
            case LocalSetupError.pinReplacedRetryStateKept:
                // The Keychain holds the new PIN; saying it wasn't saved would send the person for a code they don't need.
                step = .savedButLocked(message: "Your new PIN is saved. Use it on the PIN screen once any wait ends.")
            case is PINRecoveryError:
                show(error)
            default:
                // The code is used up on the server, so trying again needs a new one.
                step = .failed(message: "Your new PIN could not be saved. Send a new code to try again.")
            }
        }
    }

    /// Final: stops whatever is in flight from changing anything, and refuses every later send, verify or save. The
    /// coordinator drops the flow right after.
    func cancel() {
        isCancelled = true
        _ = generations.next()
        firstPIN = nil
        challengeID = nil
    }

    private func show(_ error: Error) {
        switch error as? PINRecoveryError {
        case .sessionEnded, .installationNotBound, .otherAccountSignedIn:
            step = .signInRequired(message: Self.message(for: error))
        default:
            step = .failed(message: Self.message(for: error))
        }
    }

    /// What the person reads for each failure. Never includes the code they typed.
    static func message(for error: Error) -> String {
        guard let error = error as? PINRecoveryError else {
            return "PIN recovery is not available right now. Check your connection and try again."
        }
        switch error {
        case .invalidCode: return "That code is incorrect. Check the email and try again."
        case .attemptsExhausted: return "Too many incorrect codes. Send a new code."
        case .expired: return "This code has expired. Send a new code."
        case .noChallenge: return "This code is no longer valid. Send a new code."
        case .rateLimited(let seconds):
            guard let seconds, seconds > 0 else { return "Too many codes were requested. Try again later." }
            return "Too many codes were requested. Try again in \(waitText(seconds))."
        case .emailUnavailable: return "Your account email can't be used for recovery right now. Try again later."
        case .deliveryFailed: return "The code could not be emailed. Send a new code."
        case .unavailable: return "PIN recovery is not available right now. Check your connection and try again."
        case .invalidRequest: return "Something went wrong. Send a new code."
        case .installationNotBound: return "This iPhone is no longer registered to your account. Sign in again, then choose Forgot PIN."
        case .sessionEnded: return "Your session has ended. Sign in first, then enter your PIN or choose Forgot PIN."
        case .serverRejected: return "The server could not verify this session. Try again later."
        case .otherAccountSignedIn: return "This iPhone is signed in to a different account. Sign in again, then choose Forgot PIN."
        }
    }

    /// Seconds under a minute as seconds; anything longer rounded up to whole minutes, then hours past 90 minutes.
    static func waitText(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) \(seconds == 1 ? "second" : "seconds")" }
        let minutes = (seconds + 59) / 60
        if minutes <= 90 { return "\(minutes) \(minutes == 1 ? "minute" : "minutes")" }
        let hours = (minutes + 59) / 60
        return "\(hours) hours"
    }
}
