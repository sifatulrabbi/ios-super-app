import Foundation
import Testing
import WebKit
@testable import BrowserModule

/// The decisions the web view's configuration and its WebKit delegates take from here. They only pass these on; the
/// simulator tests in the app cover that wiring.
struct BrowserPolicyTests {
    /// Every kind of request (camera, microphone, both) gets this one answer.
    @Test func cameraAndMicrophoneAreDenied() {
        #expect(BrowserPolicy.mediaCapture == .deny)
    }

    @Test func motionAndOrientationAreDenied() {
        #expect(BrowserPolicy.motionAndOrientation == .deny)
    }

    /// ISA-89: videos play inside the page, and only sound needs a tap to start, as in Safari, so a feed's muted videos
    /// play in place instead of each opening the full-screen player.
    @Test func videosPlayInThePageAndOnlySoundNeedsATap() {
        #expect(BrowserPolicy.playsVideoInline)
        #expect(BrowserPolicy.mediaRequiringUserAction == .audio)
    }

    /// `URLCredentialStorage` is shared by the whole app, not kept per data store, so the Browser never answers a challenge
    /// with a credential of its own (which could be saved for every account); WebKit's default handling decides.
    @Test func authChallengesGetTheDefaultHandling() {
        #expect(BrowserPolicy.authChallenge == .performDefaultHandling)
    }

    @Test(arguments: ["http://example.com", "https://example.com", "about:blank", "data:text/html,hi", "blob:https://example.com/1"])
    func webSchemesMayLoad(_ address: String) {
        #expect(BrowserPolicy.allowsNavigation(to: URL(string: address)))
    }

    @Test(arguments: ["tel:123", "mailto:a@example.com", "itms-apps://apps.apple.com/app/id1", "file:///etc/hosts", "myapp://open", "javascript:alert(1)"])
    func otherSchemesAreCancelled(_ address: String) {
        #expect(!BrowserPolicy.allowsNavigation(to: URL(string: address)))
    }

    @Test func aNavigationWithNoAddressIsCancelled() {
        #expect(!BrowserPolicy.allowsNavigation(to: nil))
    }

    /// ISA-92: WebKit's private "allow without trying an app link"; plain `.allow` lets another app open the link.
    @Test func aVPNPageNeverHandsALinkToAnotherApp() {
        let site = URL(string: "https://maps.apple.com/?q=x")
        #expect(BrowserPolicy.navigation(to: site, isVPN: true).rawValue == 3)
        #expect(BrowserPolicy.navigation(to: site, isVPN: false) == .allow)
        #expect(BrowserPolicy.navigation(to: URL(string: "tel:123"), isVPN: true) == .cancel)
    }

    /// B1 has one tab, so a link that asks for a new window (`target=_blank`, `window.open`) opens in the same one.
    @Test func aNewWindowLoadsInTheSameTabWhenItsAddressMayLoad() {
        #expect(BrowserPolicy.loadsNewWindowInPlace(URL(string: "https://example.com/x")))
        #expect(!BrowserPolicy.loadsNewWindowInPlace(URL(string: "tel:123")))
        #expect(!BrowserPolicy.loadsNewWindowInPlace(nil))
    }

    @Test(arguments: [
        (NSURLErrorNotConnectedToInternet, BrowserLoadFailure.offline),
        (NSURLErrorNetworkConnectionLost, .offline),
        (NSURLErrorCannotFindHost, .hostNotFound),
        (NSURLErrorDNSLookupFailed, .hostNotFound),
        (NSURLErrorCannotConnectToHost, .cannotConnect),
        (NSURLErrorTimedOut, .timedOut),
        (NSURLErrorSecureConnectionFailed, .secureConnectionFailed),
        (NSURLErrorServerCertificateUntrusted, .secureConnectionFailed),
        (NSURLErrorBadServerResponse, .other),
    ])
    func networkErrorsBecomeAFailureWithNoData(_ code: Int, _ failure: BrowserLoadFailure) {
        let error = NSError(domain: NSURLErrorDomain, code: code, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://secret.example/token")!])
        #expect(BrowserPolicy.loadFailure(from: error) == failure)
    }

    /// A stopped load and a navigation the policy cancelled (a `tel:` link, say) aren't failures to show.
    @Test func cancelledAndInterruptedLoadsAreNotFailures() {
        #expect(BrowserPolicy.loadFailure(from: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)) == nil)
        #expect(BrowserPolicy.loadFailure(from: NSError(domain: "WebKitErrorDomain", code: 102)) == nil)
        #expect(BrowserPolicy.loadFailure(from: NSError(domain: "WebKitErrorDomain", code: 101)) == .other)
    }

    /// The failing address comes from the error, so Retry loads the page that failed, not the one shown before it.
    @Test func theFailingAddressIsReadFromTheError() {
        let url = URL(string: "http://127.0.0.1:1/one")!
        #expect(BrowserPolicy.failingURL(of: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: url])) == url)
        #expect(BrowserPolicy.failingURL(of: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)) == nil)
    }
}
