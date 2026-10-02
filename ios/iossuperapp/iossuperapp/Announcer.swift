import Accessibility
import Foundation

/// Speaks a short status to VoiceOver when it appears on screen without the person's focus on it: a wrong PIN, a
/// lockout, a Forgot PIN error, a notice on the next screen (ISA-59). Callers pass only the on-screen text, which never
/// includes what was typed. Announced from the model when the message is set, never from a view, so a re-render can't
/// repeat one.
@MainActor protocol Announcer {
    func announce(_ message: String)
}

/// Announces nothing: for compositions and tests that don't care.
@MainActor struct NoAnnouncer: Announcer {
    func announce(_ message: String) {}
}

/// The live VoiceOver announcement. High priority: it interrupts whatever VoiceOver was reading (usually the button just
/// tapped) and isn't cut off by the screen updating right after. Does nothing when VoiceOver is off.
@MainActor struct VoiceOverAnnouncer: Announcer {
    func announce(_ message: String) {
        var text = AttributedString(message)
        text.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(text).post()
    }
}
