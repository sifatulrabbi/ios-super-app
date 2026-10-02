import SwiftUI

/// What VoiceOver hears for a PIN field: how many digits are typed, never which. A secure field's own value is a row
/// of dots, and an empty one reads its placeholder as if it were typed text.
enum PINEntryAccessibility {
    static let length = 6

    static func value(for input: String) -> String {
        let count = input.count
        if count > length { return "\(count) digits entered, \(length) needed" }
        return "\(count) of \(length) digits entered"
    }
}

extension View {
    /// Labels a PIN field and replaces its value with the digit count.
    func pinEntryAccessibility(label: String, input: String) -> some View {
        accessibilityLabel(label)
            .accessibilityValue(PINEntryAccessibility.value(for: input))
    }
}
