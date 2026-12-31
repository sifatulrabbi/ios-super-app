import Foundation
#if os(iOS)
import AVFoundation
#endif

/// The app's audio session, as the Browser needs it (ISA-90). With the app's `audio` background mode, the playback
/// category is what lets a page's sound, and a video in picture in picture, carry on after the user leaves the app.
enum BrowserAudioSession {
    /// Sets the category only. The session isn't activated here, so no other app's audio is interrupted until a page
    /// plays: WebKit activates it then. The category stays for the app's life; no other part of the app plays sound.
    /// Playback, like Safari's video, ignores the silent switch.
    static func setUpForPlayback() throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        #endif
    }
}
