import Foundation
import Testing
@testable import iossuperapp

/// The app's Info.plist, read from the running app (these tests run inside it).
struct AppTransportSecurityTests {
    /// The Browser may load plain-http pages (ISA-74), and that is the only loosening: the app's own requests (WorkOS,
    /// the API) keep full App Transport Security. Any other key here (`NSAllowsArbitraryLoads`, exception domains,
    /// local networking) fails this test.
    @Test func onlyArbitraryLoadsInWebContentIsAllowed() throws {
        let ats = try #require(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any])
        #expect(ats.keys.sorted() == ["NSAllowsArbitraryLoadsInWebContent"])
        #expect(ats["NSAllowsArbitraryLoadsInWebContent"] as? Bool == true)
    }

    /// No feature asks for the camera, microphone or location yet, so the app declares no usage for them. The Browser
    /// denies pages' camera and microphone requests itself, and without the location key iOS never asks (ISA-74, ISA-77).
    @Test func infoPlistHasNoCaptureOrLocationUsageDescriptions() {
        for key in ["NSCameraUsageDescription", "NSMicrophoneUsageDescription", "NSLocationWhenInUseUsageDescription", "NSLocationAlwaysAndWhenInUseUsageDescription"] {
            #expect(Bundle.main.object(forInfoDictionaryKey: key) == nil, "\(key) is declared")
        }
    }

    /// The Browser's audio, and a video in picture in picture, play on after the user leaves the app only with the `audio`
    /// background mode (ISA-90), and no other mode is declared. The simulator doesn't stop an app's sound without it, so
    /// the Browser's UI test can't catch a missing mode; this does.
    @Test func theOnlyBackgroundModeIsAudio() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] == ["audio"])
    }
}
