import Foundation
import Testing
@testable import iossuperapp

struct PINLockoutPolicyTests {
    @Test func onlyEachBlockOfFiveFailuresStartsALockout() {
        for failures in [0, 1, 4, 6, 9, 11, 14, 16, 19, 21] {
            #expect(PINLockoutPolicy.lockoutMilliseconds(afterFailures: failures) == nil)
        }
    }

    @Test func lockoutTiersMatchTheSpec() {
        #expect(PINLockoutPolicy.lockoutMilliseconds(afterFailures: 5) == 30_000)
        #expect(PINLockoutPolicy.lockoutMilliseconds(afterFailures: 10) == 300_000)
        #expect(PINLockoutPolicy.lockoutMilliseconds(afterFailures: 15) == 1_800_000)
        #expect(PINLockoutPolicy.lockoutMilliseconds(afterFailures: 20) == 1_800_000)
        #expect(PINLockoutPolicy.lockoutMilliseconds(afterFailures: 100) == 1_800_000)
    }
}

struct PINLockoutTimingTests {
    private let start = ClockReading(wallMilliseconds: 1_000_000, bootID: "boot-1", uptimeMilliseconds: 50_000)
    private var lockout: PINLockout { PINLockout(startedAt: start, durationMilliseconds: 30_000) }

    @Test func withinOneBootWallClockChangesInEitherDirectionAreIgnored() {
        for wallChange in [Int64(3_600_000), -3_600_000, 0] {
            let later = ClockReading(wallMilliseconds: 1_010_000 + wallChange, bootID: "boot-1", uptimeMilliseconds: 60_000)
            #expect(lockout.remainingMilliseconds(at: later) == 20_000, "wall change \(wallChange)")
        }
    }

    @Test func afterARebootTheWallClockIsUsedAndABackwardClockRestartsTheLockout() {
        #expect(lockout.remainingMilliseconds(at: ClockReading(wallMilliseconds: 1_010_000, bootID: "boot-2", uptimeMilliseconds: 1_000)) == 20_000)
        #expect(lockout.remainingMilliseconds(at: ClockReading(wallMilliseconds: 900_000, bootID: "boot-2", uptimeMilliseconds: 1_000)) == 30_000)
    }

    @Test func missingBootIDFallsBackToTheWallClock() {
        let unknownStart = PINLockout(startedAt: ClockReading(wallMilliseconds: 1_000_000, bootID: nil, uptimeMilliseconds: 50_000), durationMilliseconds: 30_000)
        #expect(unknownStart.remainingMilliseconds(at: ClockReading(wallMilliseconds: 1_010_000, bootID: nil, uptimeMilliseconds: 60_000)) == 20_000)
        #expect(lockout.remainingMilliseconds(at: ClockReading(wallMilliseconds: 1_010_000, bootID: nil, uptimeMilliseconds: 60_000)) == 20_000)
    }

    @Test func timeSinceBootGoingBackwardInTheSameBootFallsBackToTheWallClock() {
        #expect(lockout.remainingMilliseconds(at: ClockReading(wallMilliseconds: 1_010_000, bootID: "boot-1", uptimeMilliseconds: 40_000)) == 20_000)
    }

    @Test func reanchoringNeverMovesTheSavedWallClockStartEarlier() {
        // Clock set back a day within the same boot, then checked: the saved wall-clock start must stay put,
        // or restoring the clock and rebooting would read a day as elapsed.
        let backward = ClockReading(wallMilliseconds: 1_010_000 - 86_400_000, bootID: "boot-1", uptimeMilliseconds: 60_000)
        let saved = lockout.reanchored(at: backward)
        #expect(saved.startedAt.wallMilliseconds == 1_000_000)
        #expect(saved.remainingMilliseconds(at: backward) == 20_000)
        #expect(saved.remainingMilliseconds(at: ClockReading(wallMilliseconds: 1_020_000, bootID: "boot-2", uptimeMilliseconds: 1_000)) == 10_000)
    }

    @Test func withoutABootIDABackwardClockRestartsTheLockoutFromNowAndItThenRunsOut() {
        let unknownBoot = PINLockout(startedAt: ClockReading(wallMilliseconds: 1_000_000, bootID: nil, uptimeMilliseconds: 50_000), durationMilliseconds: 30_000)
        let backward = ClockReading(wallMilliseconds: 1_000_000 - 86_400_000, bootID: nil, uptimeMilliseconds: 60_000)
        let saved = unknownBoot.reanchored(at: backward)
        #expect(saved.remainingMilliseconds(at: backward) == 30_000)
        let later = ClockReading(wallMilliseconds: backward.wallMilliseconds + 30_000, bootID: nil, uptimeMilliseconds: 90_000)
        #expect(saved.remainingMilliseconds(at: later) == 0)
    }

    @Test func savedPINValidationRejectsAnotherWorkspaceOrAMalformedCredential() throws {
        let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
        let good = PINCredential(version: 1, workspaceID: workspaceID, salt: Data(repeating: 1, count: 32), rounds: PBKDF2PINHasher.minimumRounds, derivedVerifier: Data(repeating: 2, count: 32), createdAtMilliseconds: 0)
        #expect(try good.validated(for: workspaceID) == good)
        #expect(throws: LocalSetupError.invalidCredential) { try good.validated(for: "01BX5ZZKBKACTAV9WEVGEMMVRZ") }
        let malformed = PINCredential(version: 1, workspaceID: workspaceID, salt: Data(), rounds: 1, derivedVerifier: Data(), createdAtMilliseconds: 0)
        #expect(throws: LocalSetupError.invalidCredential) { try malformed.validated(for: workspaceID) }
    }

    @Test func reanchoringKeepsTheRemainingTimeAndMovesToTheNewBoot() {
        let now = ClockReading(wallMilliseconds: 1_010_000, bootID: "boot-2", uptimeMilliseconds: 1_000)
        let moved = lockout.reanchored(at: now)
        #expect(moved.startedAt.bootID == "boot-2")
        #expect(moved.remainingMilliseconds(at: now) == 20_000)
        #expect(moved.remainingMilliseconds(at: ClockReading(wallMilliseconds: 5_000_000, bootID: "boot-2", uptimeMilliseconds: 6_000)) == 15_000)
    }
}
