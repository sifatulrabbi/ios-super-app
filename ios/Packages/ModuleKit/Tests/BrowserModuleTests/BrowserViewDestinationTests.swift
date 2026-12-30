#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import SwiftUI
import Foundation
import Testing
import ModuleKit
@testable import BrowserModule

/// The `tab:` wiring end to end on the view side: `makeRootView` hands the session's destination to the screen, and the
/// screen's task follows it.
@MainActor struct BrowserViewDestinationTests {
    @Test(.timeLimit(.minutes(1))) func theRootViewFollowsItsSessionsDestination() async throws {
        let a = "01J9ZQ3M6V8X0B2C4D5E6F7G8A"
        let b = "01J9ZQ3M6V8X0B2C4D5E6F7G8B"
        let services = try TestServices()
        let saved = SavedTabs(tabs: [SavedTab(id: a, url: URL(string: "https://example.com/a")!, title: "A"), SavedTab(id: b, url: URL(string: "https://example.com/b")!, title: "B")], selectedID: a)
        let module = BrowserModule(context: services.context(), engine: FakeBrowserEngine(), repository: InMemoryBrowserTabRepository(saved))
        try await module.start()
        let session = ModuleSession(id: "S1", destination: "tab:\(b)")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 480), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: module.makeRootView(session: session))
        window.layoutIfNeeded()

        let model = module.screen.model(for: session)
        #expect(await eventually { window.displayIfNeeded(); return model.selectedTabID == b })
        window.contentView = nil
        window.close()
        await module.stop()
    }
}
#endif
