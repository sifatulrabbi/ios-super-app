import Testing
import CoreGraphics
@testable import iossuperapp

/// ISA-86: when a swipe from a screen edge counts. Only a finished swipe acts (no live preview): far enough inward, or a
/// quick flick inward.
struct EdgeSwipeTests {
    @Test func farEnoughInwardCompletes() {
        #expect(EdgeSwipe.completes(from: .left, translationX: EdgeSwipe.minimumDistance, velocityX: 0))
        #expect(EdgeSwipe.completes(from: .right, translationX: -EdgeSwipe.minimumDistance, velocityX: 0))
    }

    @Test func aQuickFlickInwardCompletesEvenWhenShort() {
        #expect(EdgeSwipe.completes(from: .left, translationX: 10, velocityX: EdgeSwipe.minimumFlickVelocity))
        #expect(EdgeSwipe.completes(from: .right, translationX: -10, velocityX: -EdgeSwipe.minimumFlickVelocity))
    }

    @Test func aShortSlowDragDoesNotComplete() {
        #expect(!EdgeSwipe.completes(from: .left, translationX: EdgeSwipe.minimumDistance - 1, velocityX: EdgeSwipe.minimumFlickVelocity - 1))
        #expect(!EdgeSwipe.completes(from: .right, translationX: -(EdgeSwipe.minimumDistance - 1), velocityX: -(EdgeSwipe.minimumFlickVelocity - 1)))
    }

    /// A finger that went in and came back out, or that flicks back toward its edge, changed its mind.
    @Test func theWrongDirectionNeverCompletes() {
        #expect(!EdgeSwipe.completes(from: .left, translationX: -200, velocityX: 0))
        #expect(!EdgeSwipe.completes(from: .right, translationX: 200, velocityX: 0))
        #expect(!EdgeSwipe.completes(from: .left, translationX: 200, velocityX: -EdgeSwipe.minimumFlickVelocity), "Far, but flicked back")
        #expect(!EdgeSwipe.completes(from: .right, translationX: -200, velocityX: EdgeSwipe.minimumFlickVelocity), "Far, but flicked back")
    }
}
