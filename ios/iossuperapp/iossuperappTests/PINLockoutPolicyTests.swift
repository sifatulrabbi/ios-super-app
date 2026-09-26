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
