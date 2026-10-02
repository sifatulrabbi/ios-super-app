import Testing
@testable import iossuperapp

/// ISA-50: VoiceOver hears how many PIN digits are typed, never which ones.
struct PINEntryAccessibilityTests {
    @Test func saysHowManyOfTheSixDigitsAreEntered() {
        #expect(PINEntryAccessibility.value(for: "") == "0 of 6 digits entered")
        #expect(PINEntryAccessibility.value(for: "9") == "1 of 6 digits entered")
        #expect(PINEntryAccessibility.value(for: "924") == "3 of 6 digits entered")
        #expect(PINEntryAccessibility.value(for: "004286") == "6 of 6 digits entered")
    }

    @Test func tooManyDigitsSaysSixAreNeeded() {
        #expect(PINEntryAccessibility.value(for: "0042861") == "7 digits entered, 6 needed")
    }

    /// The value depends only on how many digits there are, so it can never leak them.
    @Test func neverDependsOnWhichDigitsAreTyped() {
        for length in 0...8 {
            let zeros = String(repeating: "0", count: length)
            let nines = String(repeating: "9", count: length)
            #expect(PINEntryAccessibility.value(for: zeros) == PINEntryAccessibility.value(for: nines))
        }
        #expect(!PINEntryAccessibility.value(for: "92417").contains("92417"))
        #expect(!PINEntryAccessibility.value(for: "924").contains("9"))
    }
}
