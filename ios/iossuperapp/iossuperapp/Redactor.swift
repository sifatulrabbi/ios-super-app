import Foundation

/// Masks secrets in text before it is written to the diagnostic log or exported. This is the redaction boundary: the log
/// never holds tokens, passwords, PINs, OTPs, cookies, authorization headers, or email addresses. Rules run in order, and
/// each replaces only the secret part, so the surrounding words stay readable.
nonisolated enum Redactor {
    static let mask = "[redacted]"

    private static let rules: [(NSRegularExpression, String)] = [
        // JSON Web Tokens: three base64url parts, the first starting with a JSON header.
        (#"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#, mask),
        // Header values: everything after the header name to the end of the line.
        (#"(?i)\b(authorization|set-cookie|cookie)(\s*[:=]\s*)[^\n]+"#, "$1$2\(mask)"),
        (#"(?i)\b(bearer)\s+[A-Za-z0-9._~+/=-]+"#, "$1 \(mask)"),
        // Secret-looking query parameters and key=value pairs.
        (#"(?i)\b(access_token|refresh_token|id_token|token|code|client_secret|secret|password|passcode|api[_-]?key)(\s*[:=]\s*)[^\s&;,]+"#, "$1$2\(mask)"),
        // WorkOS-style API keys.
        (#"\bsk_(?:test|live)_[A-Za-z0-9]+"#, mask),
        // PINs, OTPs, and codes named in the text: "pin 004286", "otp 739102", "code: 551203".
        (#"(?i)\b(pin|otp|code|passcode)(\s*[:=]?\s*)\d{4,8}\b"#, "$1$2\(mask)"),
        // Email addresses.
        (#"(?i)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, mask),
    ].map { pattern, template in (try! NSRegularExpression(pattern: pattern), template) }

    static func redact(_ text: String) -> String {
        rules.reduce(text) { result, rule in
            rule.0.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: rule.1)
        }
    }
}
