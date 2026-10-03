import Foundation
import Security

/// Canonical ULIDs: 26 uppercase Crockford base-32 characters, a 48-bit millisecond time then 80 random bits. The app uses
/// them for installation, workspace, session, and other local IDs; modules use them for their own records (Notes' note
/// IDs), so the format lives here, in the API every module may import. They are identifiers, never credentials.
public enum ULID {
    /// The system's random source failed; no ID was made.
    public struct RandomSourceFailed: Error, Equatable {
        public let status: OSStatus
    }

    /// Crockford base 32, as ASCII bytes: the digit `n` is `alphabet[n]`.
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
    private static let alphabetSet = Set(alphabet)

    /// A new ULID for the current time, with 80 bits from the system's secure random source.
    public static func new() throws -> String {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in 0..<6 { bytes[index] = UInt8((now >> (40 - index * 8)) & 0xff) }
        let status = SecRandomCopyBytes(kSecRandomDefault, 10, &bytes[6])
        guard status == errSecSuccess else { throw RandomSourceFailed(status: status) }
        var output = ""
        for character in 0..<26 {
            var digit = 0
            for bit in 0..<5 {
                let source = character * 5 + bit - 2
                digit <<= 1
                if source >= 0 && source < 128 {
                    digit |= Int((bytes[source / 8] >> (7 - source % 8)) & 1)
                }
            }
            output.unicodeScalars.append(Unicode.Scalar(alphabet[digit]))
        }
        return output
    }

    /// Whether `value` is a canonical ULID: 26 characters from the uppercase alphabet, the first at most `7` so it fits
    /// in 128 bits. Lowercase is refused here; normalize case at the input boundary first.
    public static func isCanonical(_ value: String) -> Bool {
        let characters = Array(value.utf8)
        guard characters.count == 26, let first = characters.first, first >= 48, first <= 55 else { return false }
        return characters.allSatisfy { alphabetSet.contains($0) }
    }
}
