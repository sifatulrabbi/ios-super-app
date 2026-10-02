import Foundation
import SQLite3
import Testing
@testable import iossuperapp

struct LocalAccountUnlockTests {
    private static let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    private static let start: Int64 = 1_800_000_000_000

    @Test func noStoreMeansNoRememberedAccountAndCreatesNothing() async throws {
        let root = Self.makeRoot()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: UnlockTestCredentials())

        #expect(try await service.rememberedAccount(accountID: "user_server") == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func rememberedAccountIsTheReadyAccountForThatUserOnly() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = UnlockTestClock(Self.start)
        let service = LocalAccountSetupService(rootURL: root, credentialStore: UnlockTestCredentials(), pinHasher: UnlockTestHasher(), nowMilliseconds: clock.read, bootClock: clock.boot)
        guard case let .needsPIN(first) = try await service.prepare(accountID: "user_one"),
              case let .needsPIN(second) = try await service.prepare(accountID: "user_two"),
              case .needsPIN = try await service.prepare(accountID: "user_pending") else {
            Issue.record("Each new account should need a first PIN")
            return
        }
        try await service.createPIN(accountID: "user_one", workspaceID: first, pin: "111111")
        clock.advance(1_000)
        try await service.createPIN(accountID: "user_two", workspaceID: second, pin: "222222")
        #expect(try await service.rememberedAccount(accountID: "user_one") == RememberedAccount(accountID: "user_one", workspaceID: first))
        #expect(try await service.rememberedAccount(accountID: "user_two") == RememberedAccount(accountID: "user_two", workspaceID: second))
        #expect(try await service.rememberedAccount(accountID: "user_pending") == nil)
        #expect(try await service.rememberedAccount(accountID: "user_unknown") == nil)
    }

    @Test func correctPINUnlocksAndWrongPINDoesNot() async throws {
        let (service, root, _, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004287") == .wrongPIN)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked)
    }

    @Test func unlockAndPrepareNeverOpenTheShellDatabase() async throws {
        let (service, root, _, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        // Unreadable bytes make any SQLite open fail, so success proves the file stayed closed.
        try Data("not a database".utf8).write(to: Self.shellURL(root))

        #expect(try await service.prepare(accountID: "user_server") == .existingPINRequired(workspaceID: Self.workspaceID))
        #expect(try await service.rememberedAccount(accountID: "user_server") == RememberedAccount(accountID: "user_server", workspaceID: Self.workspaceID))
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked)
        await #expect(throws: (any Error).self) {
            try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        }
    }

    @Test func openWorkspaceSucceedsForTheMatchingReadyAccountOnly() async throws {
        let (service, root, _, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }

        try await service.openWorkspace(accountID: "user_server", workspaceID: Self.workspaceID)
        await #expect(throws: LocalSetupError.damagedWorkspace) {
            try await service.openWorkspace(accountID: "another_user", workspaceID: Self.workspaceID)
        }
    }

    @Test func everyLockoutTierIsReachedAndTheCorrectPINIsRefusedWhileLocked() async throws {
        let (service, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }

        for (tier, duration) in [(1, Int64(30_000)), (2, 300_000), (3, 1_800_000), (4, 1_800_000)] {
            for _ in 1...4 {
                #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") == .wrongPIN, "tier \(tier)")
            }
            #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") == .lockedOut(retryAfterMilliseconds: duration))
            clock.advance(duration - 1)
            #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 1))
            clock.advance(1)
        }
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked)
    }

    @Test func attemptsDuringLockoutAreNotCountedAndDoNotExtendIt() async throws {
        let (service, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }

        clock.advance(10_000)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") == .lockedOut(retryAfterMilliseconds: 20_000))
        clock.advance(20_000)
        // The sixth counted failure is not a lockout boundary.
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") == .wrongPIN)
    }

    @Test func lockoutAndRetryCountSurviveAProcessRestart() async throws {
        let (service, root, clock, credentials) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }
        clock.advance(5_000)

        let restarted = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), nowMilliseconds: clock.read, bootClock: clock.boot)
        #expect(try await restarted.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 25_000))
        clock.advance(25_000)
        for _ in 1...4 {
            #expect(try await restarted.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") == .wrongPIN)
        }
        #expect(try await restarted.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") == .lockedOut(retryAfterMilliseconds: 300_000))
    }

    @Test func successResetsTheRetryCount() async throws {
        let (service, root, _, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...4 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked)

        for _ in 1...4 {
            #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") == .wrongPIN)
        }
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") == .lockedOut(retryAfterMilliseconds: 30_000))
    }

    @Test func movingTheClockBackwardWithinABootIsIgnored() async throws {
        let (service, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }
        clock.advance(10_000)

        clock.changeWallClock(by: -3_600_000)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 20_000))
        clock.advance(19_999)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 1))
        clock.advance(1)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked)
    }

    @Test func movingTheClockForwardDoesNotShortenALockout() async throws {
        let (service, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }

        clock.changeWallClock(by: 31 * 60_000)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 30_000))
        clock.advance(30_000)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked)
    }

    @Test func afterARebootTheLockoutContinuesAndIsThenTrackedByTheNewBoot() async throws {
        let (service, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }
        clock.advance(10_000)

        clock.reboot()
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 20_000))
        clock.changeWallClock(by: 3_600_000)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 20_000))
        clock.advance(20_000)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked)
    }

    @Test func afterARebootABackwardClockRestartsTheLockout() async throws {
        let (service, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }
        clock.advance(10_000)

        clock.reboot()
        clock.changeWallClock(by: -3_600_000)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 30_000))
    }

    @Test func retryRowsWithoutTimeSinceBootFallBackToTheWallClock() async throws {
        // Pre-v3 rows have neither column; a damaged row may have only the boot ID. Neither may end a lockout early.
        for bootID in [nil, "boot-1"] as [String?] {
            let (service, root, clock, _) = try await Self.readyService()
            defer { try? FileManager.default.removeItem(at: root) }
            clock.advance(3_600_000)
            let bootValue = bootID.map { "'\($0)'" } ?? "NULL"
            let lockedAt = clock.read() - 10_000
            var connection: OpaquePointer?
            #expect(sqlite3_open(root.appendingPathComponent("global.sqlite").path, &connection) == SQLITE_OK)
            #expect(sqlite3_exec(connection, "INSERT INTO pin_retry_state (workspace_id, failed_attempts, locked_at_ms, lockout_ms, locked_boot_id, locked_at_uptime_ms) VALUES ('\(Self.workspaceID)', 5, \(lockedAt), 30000, \(bootValue), NULL)", nil, nil, nil) == SQLITE_OK)
            sqlite3_close(connection)

            #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 20_000), "boot \(bootID ?? "nil")")
        }
    }

    @Test func interruptedFirstSetupWithASavedPINIsRememberedOfflineAfterARestart() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = UnlockTestClock(Self.start)
        let credentials = UnlockTestCredentials()
        credentials.throwAfterAdd = true
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { Self.workspaceID }, nowMilliseconds: clock.read, bootClock: clock.boot)
        _ = try await service.prepare(accountID: "user_server")
        await #expect(throws: LocalSetupError.invalidCredential) {
            try await service.createPIN(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
        }

        let restarted = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), nowMilliseconds: clock.read, bootClock: clock.boot)
        #expect(try await restarted.rememberedAccount(accountID: "user_server") == RememberedAccount(accountID: "user_server", workspaceID: Self.workspaceID))
        #expect(try await restarted.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked)
    }

    @Test func pendingAccountWithoutASavedPINIsNotRemembered() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAccountSetupService(rootURL: root, credentialStore: UnlockTestCredentials(), pinHasher: UnlockTestHasher(), makeWorkspaceID: { Self.workspaceID })
        _ = try await service.prepare(accountID: "user_server")

        #expect(try await service.rememberedAccount(accountID: "user_server") == nil)
    }

    @Test func recoveryFailsLikePrepareForABadSavedPINOrAMissingWorkspace() async throws {
        let foreign = PINCredential(version: 1, workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ", salt: Data(repeating: 1, count: 32), rounds: PBKDF2PINHasher.minimumRounds, derivedVerifier: Data(repeating: 2, count: 32), createdAtMilliseconds: 0)
        let malformed = PINCredential(version: 1, workspaceID: Self.workspaceID, salt: Data(repeating: 1, count: 32), rounds: 1, derivedVerifier: Data(repeating: 2, count: 32), createdAtMilliseconds: 0)
        let cases: [(PINCredential, Bool, LocalSetupError)] = [(foreign, false, .invalidCredential), (malformed, false, .invalidCredential), (malformed.withValidRounds, true, .damagedWorkspace)]
        for (credential, removeShell, expected) in cases {
            let root = Self.makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let credentials = UnlockTestCredentials()
            let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { Self.workspaceID })
            _ = try await service.prepare(accountID: "user_server")
            credentials.force(credential, forWorkspace: Self.workspaceID)
            if removeShell { try FileManager.default.removeItem(at: Self.shellURL(root)) }

            await #expect(throws: expected) { try await service.rememberedAccount(accountID: "user_server") }
            await #expect(throws: expected) { try await service.prepare(accountID: "user_server") }
            // lockoutRemaining only accepts ready accounts, so this proves the row was not marked ready.
            await #expect(throws: LocalSetupError.damagedWorkspace) {
                try await service.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID)
            }
        }
    }

    @Test func readyAccountWithABadSavedPINOrMissingWorkspaceFailsAtLaunchLikePrepare() async throws {
        let foreign = PINCredential(version: 1, workspaceID: "01BX5ZZKBKACTAV9WEVGEMMVRZ", salt: Data(repeating: 1, count: 32), rounds: PBKDF2PINHasher.minimumRounds, derivedVerifier: Data(repeating: 2, count: 32), createdAtMilliseconds: 0)
        let malformed = PINCredential(version: 1, workspaceID: Self.workspaceID, salt: Data(repeating: 1, count: 32), rounds: 1, derivedVerifier: Data(repeating: 2, count: 32), createdAtMilliseconds: 0)
        let cases: [(PINCredential?, Bool, LocalSetupError)] = [(foreign, false, .invalidCredential), (malformed, false, .invalidCredential), (nil, true, .damagedWorkspace)]
        for (credential, removeShell, expected) in cases {
            let (service, root, _, credentials) = try await Self.readyService()
            defer { try? FileManager.default.removeItem(at: root) }
            if let credential { credentials.force(credential, forWorkspace: Self.workspaceID) }
            if removeShell { try FileManager.default.removeItem(at: Self.shellURL(root)) }

            await #expect(throws: expected) { try await service.rememberedAccount(accountID: "user_server") }
            await #expect(throws: expected) { try await service.prepare(accountID: "user_server") }
        }
    }

    @Test func lockoutCheckAfterARebootWithABackwardClockRestartsAndThenEnds() async throws {
        let (service, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }

        clock.reboot()
        clock.changeWallClock(by: -3_600_000)
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID) == 30_000)
        clock.advance(30_000)
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID) == nil)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .unlocked)
    }

    @Test func checkingWithTheClockSetBackThenRestoringItAndRebootingKeepsTheLockout() async throws {
        let (service, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }

        clock.changeWallClock(by: -86_400_000)
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID) == 30_000)
        clock.changeWallClock(by: 86_400_000)
        clock.reboot()
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID) == 30_000)
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 30_000))
    }

    @Test func recoveryRejectsAMalformedStoredWorkspaceIDBeforeWritingAnything() async throws {
        let root = Self.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = UnlockTestCredentials()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { Self.workspaceID })
        _ = try await service.prepare(accountID: "user_server")
        var connection: OpaquePointer?
        #expect(sqlite3_open(root.appendingPathComponent("global.sqlite").path, &connection) == SQLITE_OK)
        #expect(sqlite3_exec(connection, "UPDATE local_accounts SET workspace_id = '../other'", nil, nil, nil) == SQLITE_OK)

        await #expect(throws: LocalSetupError.invalidWorkspaceID) { try await service.rememberedAccount(accountID: "user_server") }
        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(connection, "SELECT setup_state FROM local_accounts", -1, &statement, nil) == SQLITE_OK)
        #expect(sqlite3_step(statement) == SQLITE_ROW)
        #expect(String(cString: sqlite3_column_text(statement, 0)) == "pending_pin")
        sqlite3_finalize(statement)
        sqlite3_close(connection)
    }

    @Test func lockoutRemainingIsReadWithoutCountingAnAttempt() async throws {
        let (service, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID) == nil)
        for _ in 1...5 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }

        clock.advance(10_000)
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID) == 20_000)
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID) == 20_000)
        clock.advance(20_000)
        #expect(try await service.lockoutRemaining(accountID: "user_server", workspaceID: Self.workspaceID) == nil)
        // Five failures so far; reading did not add any, so the next failure is the sixth and does not lock.
        #expect(try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") == .wrongPIN)
    }

    @Test func systemBootClockReportsABootIDAndTimeSinceBoot() throws {
        let clock = BootClock.system
        let first = clock.uptimeMilliseconds()
        #expect(clock.bootID()?.isEmpty == false)
        #expect(clock.bootID() == clock.bootID())
        #expect(first > 0)
        #expect(clock.uptimeMilliseconds() >= first)
    }

    @Test func attemptIsRecordedBeforeVerificationSoAnInterruptedCheckStillCounts() async throws {
        let (_, root, clock, credentials) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        // A hasher that fails mid-check stands in for the process dying during PIN verification.
        let interrupted = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: InterruptedHasher(), nowMilliseconds: clock.read, bootClock: clock.boot)
        for _ in 1...5 {
            await #expect(throws: LocalSetupError.invalidCredential) {
                try await interrupted.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
            }
        }

        let restarted = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), nowMilliseconds: clock.read, bootClock: clock.boot)
        #expect(try await restarted.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286") == .lockedOut(retryAfterMilliseconds: 30_000))
    }

    @Test func failuresAndLockoutsNeverDeleteData() async throws {
        let (service, root, _, credentials) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 1...20 { _ = try await service.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "999999") }

        #expect(FileManager.default.fileExists(atPath: Self.shellURL(root).path))
        #expect(try credentials.load(workspaceID: Self.workspaceID) != nil)
        #expect(try await service.rememberedAccount(accountID: "user_server") == RememberedAccount(accountID: "user_server", workspaceID: Self.workspaceID))
    }

    @Test func missingVerifierFailsClosedWithoutDeletingTheWorkspace() async throws {
        let (_, root, clock, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }
        let emptyKeychain = LocalAccountSetupService(rootURL: root, credentialStore: UnlockTestCredentials(), pinHasher: UnlockTestHasher(), nowMilliseconds: clock.read, bootClock: clock.boot)

        // The gate still shows at launch; unlock() is where the missing verifier is reported.
        #expect(try await emptyKeychain.rememberedAccount(accountID: "user_server") == RememberedAccount(accountID: "user_server", workspaceID: Self.workspaceID))
        await #expect(throws: LocalSetupError.missingCredential) {
            try await emptyKeychain.unlock(accountID: "user_server", workspaceID: Self.workspaceID, pin: "004286")
        }
        #expect(FileManager.default.fileExists(atPath: Self.shellURL(root).path))
    }

    @Test func unlockRefusesAWorkspaceThatBelongsToAnotherAccount() async throws {
        let (service, root, _, _) = try await Self.readyService()
        defer { try? FileManager.default.removeItem(at: root) }

        await #expect(throws: LocalSetupError.damagedWorkspace) {
            try await service.unlock(accountID: "another_user", workspaceID: Self.workspaceID, pin: "004286")
        }
    }

    private static func makeRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("isa16-\(UUID().uuidString)", isDirectory: true)
    }

    private static func shellURL(_ root: URL) -> URL {
        root.appendingPathComponent("Accounts/\(workspaceID)/shell.sqlite")
    }

    private static func readyService() async throws -> (LocalAccountSetupService, URL, UnlockTestClock, UnlockTestCredentials) {
        let root = makeRoot()
        let clock = UnlockTestClock(start)
        let credentials = UnlockTestCredentials()
        let service = LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: { workspaceID }, nowMilliseconds: clock.read, bootClock: clock.boot)
        _ = try await service.prepare(accountID: "user_server")
        try await service.createPIN(accountID: "user_server", workspaceID: workspaceID, pin: "004286")
        return (service, root, clock, credentials)
    }
}

/// Wall clock plus time since boot. `advance` is real time passing; `changeWallClock` is the user editing the clock.
final class UnlockTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Int64
    private var uptime: Int64 = 60_000
    private var bootNumber = 1

    init(_ now: Int64) { self.now = now }

    var read: @Sendable () -> Int64 { { [self] in lock.withLock { now } } }

    var boot: BootClock {
        BootClock(bootID: { [self] in lock.withLock { "boot-\(bootNumber)" } }, uptimeMilliseconds: { [self] in lock.withLock { uptime } })
    }

    func advance(_ milliseconds: Int64) {
        lock.withLock {
            now += milliseconds
            uptime += milliseconds
        }
    }

    func changeWallClock(by milliseconds: Int64) { lock.withLock { now += milliseconds } }

    func reboot() {
        lock.withLock {
            bootNumber += 1
            uptime = 5_000
        }
    }
}

extension PINCredential {
    var withValidRounds: PINCredential {
        PINCredential(version: version, workspaceID: workspaceID, salt: salt, rounds: PBKDF2PINHasher.minimumRounds, derivedVerifier: derivedVerifier, createdAtMilliseconds: createdAtMilliseconds)
    }
}

/// Stores the PIN digits in the verifier so tests avoid 600k PBKDF2 rounds per attempt.
nonisolated struct UnlockTestHasher: PINHashing {
    func create(pin: String, workspaceID: String, createdAtMilliseconds: Int64) throws -> PINCredential {
        guard PINInput.isValid(pin) else { throw LocalSetupError.invalidPIN }
        return PINCredential(version: 1, workspaceID: workspaceID, salt: Data(repeating: 0x41, count: 32), rounds: PBKDF2PINHasher.minimumRounds, derivedVerifier: Self.verifier(pin), createdAtMilliseconds: createdAtMilliseconds)
    }

    func matches(pin: String, credential: PINCredential) throws -> Bool {
        guard PINInput.isValid(pin) else { throw LocalSetupError.invalidPIN }
        return credential.derivedVerifier == Self.verifier(pin)
    }

    private static func verifier(_ pin: String) -> Data {
        Data(pin.utf8) + Data(repeating: 0, count: 32 - pin.utf8.count)
    }
}

private nonisolated struct InterruptedHasher: PINHashing {
    func create(pin: String, workspaceID: String, createdAtMilliseconds: Int64) throws -> PINCredential {
        throw LocalSetupError.invalidCredential
    }

    func matches(pin: String, credential: PINCredential) throws -> Bool {
        throw LocalSetupError.invalidCredential
    }
}

final class UnlockTestCredentials: PINCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: PINCredential] = [:]
    /// Stores the credential and then fails, like the process dying right after the Keychain write.
    var throwAfterAdd = false

    /// Once a replace has stored its credential, every read fails, like a Keychain that errors on the read-back.
    var loadsFailAfterReplace = false
    private var loadsFail = false

    func load(workspaceID: String) throws -> PINCredential? {
        try lock.withLock {
            if loadsFail { throw LocalSetupError.invalidCredential }
            return values[workspaceID]
        }
    }

    /// Reads what is stored even when reads are set to fail.
    func stored(workspaceID: String) -> PINCredential? { lock.withLock { values[workspaceID] } }

    /// Puts any credential under any key, to simulate a damaged Keychain item.
    func force(_ credential: PINCredential, forWorkspace workspaceID: String) { lock.withLock { values[workspaceID] = credential } }

    func add(_ credential: PINCredential) throws {
        try lock.withLock {
            guard values[credential.workspaceID] == nil else { throw LocalSetupError.credentialAlreadyExists }
            values[credential.workspaceID] = credential
            if throwAfterAdd { throw LocalSetupError.invalidCredential }
        }
    }

    /// Stores the replacement and then fails, like the process dying right after the Keychain write.
    var throwAfterReplace = false

    func replace(_ credential: PINCredential) throws {
        try lock.withLock {
            values[credential.workspaceID] = credential
            if loadsFailAfterReplace { loadsFail = true }
            if throwAfterReplace { throw LocalSetupError.invalidCredential }
        }
    }

    func remove(workspaceID: String) throws { lock.withLock { values[workspaceID] = nil } }
}
