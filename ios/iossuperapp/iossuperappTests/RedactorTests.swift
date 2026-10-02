import Testing
@testable import iossuperapp

/// The redaction boundary: representative secrets never reach the log or an export, and ordinary text survives.
struct RedactorTests {
    @Test(arguments: [
        ("auth failed for eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.abc_DEF-123", "eyJhbGciOiJIUzI1NiJ9"),
        ("header Authorization: Bearer abc.def-123", "abc.def-123"),
        ("sent bearer s3cr3tT0ken", "s3cr3tT0ken"),
        ("Cookie: session=abcdef; other=1", "session=abcdef"),
        ("Set-Cookie: wos-session=xyz123; Path=/", "wos-session=xyz123"),
        ("GET /callback?code=01HZCODE123&state=x", "01HZCODE123"),
        ("redirect ?access_token=tok123&x=1", "tok123"),
        ("refresh_token=rt_abc999 rejected", "rt_abc999"),
        ("password: hunter2", "hunter2"),
        ("client_secret=shh_very_secret", "shh_very_secret"),
        ("key sk_test_51abcdefghijkl in env", "sk_test_51abcdefghijkl"),
        ("wrong pin 004286", "004286"),
        ("PIN=1234 locked", "1234"),
        ("otp 739102 expired", "739102"),
        ("verification code: 551203", "551203"),
        ("mail to someone.name+tag@example.co.uk failed", "someone.name+tag@example.co.uk"),
    ])
    func aSecretIsMasked(_ text: String, _ secret: String) {
        let redacted = Redactor.redact(text)
        #expect(!redacted.contains(secret), "\(redacted)")
        #expect(redacted.contains("[redacted]"))
    }

    @Test(arguments: [
        "dev.fixture failed to start: startup_failed",
        "Count: 42",
        "workspace 01ARZ3NDEKTSV4RRFFQ69G5FAV opened",
        "migration v1 to v2 completed in 120 ms",
        "module dev.notes-app took 31 s",
        "session problem: Could not restore Recents.",
    ])
    func ordinaryTextIsKept(_ text: String) {
        #expect(Redactor.redact(text) == text)
    }

    @Test func everySecretInALineIsMasked() {
        let redacted = Redactor.redact("user a@b.io pin 1234 token=xyz Bearer qqq")
        for secret in ["a@b.io", "1234", "xyz", "qqq"] { #expect(!redacted.contains(secret)) }
    }
}
