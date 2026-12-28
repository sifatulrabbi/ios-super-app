import Foundation
import WebKit

/// Why a page couldn't load, without the address or any other data, so it is safe to show and to keep.
enum BrowserLoadFailure: Equatable, Sendable {
    case offline
    case hostNotFound
    case cannotConnect
    case timedOut
    case secureConnectionFailed
    /// The page's web content process ended twice before the page could finish loading, so it isn't reloaded again on
    /// its own.
    case pageCrashed
    case other

    var message: String {
        switch self {
        case .offline: "You're offline."
        case .hostNotFound: "This site couldn't be found."
        case .cannotConnect: "This site couldn't be reached."
        case .timedOut: "This site took too long to answer."
        case .secureConnectionFailed: "A secure connection to this site couldn't be made."
        case .pageCrashed: "This page stopped working."
        case .other: "This page couldn't be opened."
        }
    }
}

/// The decisions the web view's configuration and its WebKit delegates take from here, kept apart so they can be
/// tested without a web view.
enum BrowserPolicy {
    /// The Browser never uses the camera or microphone in B1, and the app has no usage descriptions for them. A delegate
    /// must answer: without one WebKit's default is to prompt, and capturing without a usage description ends the app.
    static let mediaCapture = WKPermissionDecision.deny

    /// Device motion and orientation are denied too, so a page never prompts for them.
    static let motionAndOrientation = WKPermissionDecision.deny

    /// Videos play inside the page, as in Safari, instead of WebKit's iPhone default of opening every video in the
    /// full-screen player (ISA-89: an Instagram feed took over the screen with each video). Inline only covers a page's
    /// `playsinline` videos; WebKit still opens its player for a full-screen tap or request.
    static let playsVideoInline = true

    /// What a page can't start playing without a tap. Sound needs one, as in Safari; a muted video, like a feed's, may
    /// start on its own. WebKit's iPhone default (`.all`) keeps even muted feed videos still until tapped.
    static let mediaRequiringUserAction: WKAudiovisualMediaTypes = .audio

    /// `URLCredentialStorage` is shared by the whole app, not kept per data store, so the Browser never answers a
    /// challenge with a credential of its own, and never saves one with `.permanent` persistence (which every account
    /// would then send). WebKit's default handling decides.
    static let authChallenge = URLSession.AuthChallengeDisposition.performDefaultHandling

    /// What a navigation may load. Phone, mail, App Store and custom-app links are cancelled in B1 (they would leave the
    /// app or do nothing), as are `file:` URLs. `data:` and `blob:` stay for frames and downloads the page makes itself.
    static func allowsNavigation(to url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return ["http", "https", "about", "data", "blob"].contains(scheme)
    }

    /// Plain `.allow` lets WebKit hand a link to another site over to that site's app, which loads it on the phone's own
    /// connection. A VPN page uses WebKit's "allow without trying an app link" instead (ISA-92). It has no public name; its
    /// value is `.allow` + 2 (`_WKNavigationActionPolicyAllowWithoutTryingAppLink`). Cancelling and loading again, the
    /// public way, still opened the app after a redirect and for `target=_blank`.
    static func navigation(to url: URL?, isVPN: Bool) -> WKNavigationActionPolicy {
        guard allowsNavigation(to: url) else { return .cancel }
        guard isVPN else { return .allow }
        return WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .cancel
    }

    /// Content rules for VPN pages (ISA-92), for what WebKit doesn't send through a store's proxy:
    ///
    /// - The phone's own addresses, where another app may listen. The rules cover every address the proxy refuses anyway
    ///   (`allowed` in `internal/vpnproxy/proxy.go`), so nothing that worked stops working. WebKit has already turned other
    ///   spellings, like `http://2130706433`, into these. Names always go to the proxy.
    /// - `dns-prefetch` hints, which the phone looks up itself before iOS 27. WebKit checks them as type `ping`, so
    ///   `sendBeacon` and `<a ping>` stop too.
    static let vpnContentRules: String = {
        let refused = [
            #"0\\."#, #"10\\."#, #"127\\."#, #"169\\.254\\."#, #"192\\.168\\."#,
            #"172\\.1[6-9]\\."#, #"172\\.2[0-9]\\."#, #"172\\.3[01]\\."#,
            #"100\\.6[4-9]\\."#, #"100\\.[7-9][0-9]\\."#, #"100\\.1[01][0-9]\\."#, #"100\\.12[0-7]\\."#,
        ].map { $0 + "[0-9.]+[:/]" } + [#"\\["#]
        let addresses = refused.map { #"{"trigger":{"url-filter":"^[a-z]+://([^/]*@)?\#($0)"},"action":{"type":"block"}}"# }
        return "[" + (addresses + [#"{"trigger":{"url-filter":".*","resource-type":["ping"]},"action":{"type":"block"}}"#]).joined(separator: ",") + "]"
    }()

    /// A request for a new window (`target=_blank`, `window.open`) loads in the same tab, when its address may load at all.
    /// Opening it as a new tab needs WebKit's own configuration for the new web view (popups, `window.opener`): later.
    static func loadsNewWindowInPlace(_ url: URL?) -> Bool {
        allowsNavigation(to: url)
    }

    /// A failed navigation as the screen shows it, or nil when it isn't a failure to show: a load that was stopped
    /// (`NSURLErrorCancelled`) or a navigation the policy cancelled ("frame load interrupted", WebKit's 102).
    static func loadFailure(from error: any Error) -> BrowserLoadFailure? {
        let error = error as NSError
        if error.domain == NSURLErrorDomain {
            switch error.code {
            case NSURLErrorCancelled: return nil
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff: return .offline
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return .hostNotFound
            case NSURLErrorCannotConnectToHost: return .cannotConnect
            case NSURLErrorTimedOut: return .timedOut
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateNotYetValid, NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorClientCertificateRejected,
                 NSURLErrorClientCertificateRequired, NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return .secureConnectionFailed
            default: return .other
            }
        }
        if error.domain == "WebKitErrorDomain", error.code == 102 { return nil }
        return .other
    }

    /// The address that failed, so Retry loads it rather than the page shown before it.
    static func failingURL(of error: any Error) -> URL? {
        (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL
    }
}
