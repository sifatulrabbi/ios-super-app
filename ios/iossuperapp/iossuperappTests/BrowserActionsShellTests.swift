import Foundation
import ImageIO
import SwiftUI
import Testing
import UIKit
import BrowserContracts
import ModuleKit
import ModuleHost
@testable import BrowserModule
@testable import iossuperapp

/// The agent's Browser actions (ISA-106) on real pages: the app's own registry entry, a real `ModuleHost`, the Browser's
/// screen in a window, and pages from a local server. The package's tests cover the rules with fakes; these show that
/// WebKit's own navigations, history and pictures behave as the handlers expect. Simulator only.
@MainActor @Suite(.serialized) struct BrowserActionsShellTests {
    @MainActor private final class Shown {
        let host: ModuleHost
        let module: BrowserModule
        let server: LocalPageServer
        let window: UIWindow
        private let root: URL
        private let account: AccountContext

        init() async throws {
            server = try LocalPageServer()
            root = FileManager.default.temporaryDirectory.appendingPathComponent("isa106-\(UUID().uuidString)", isDirectory: true)
            let workspaceID = try ULID.new()
            account = AccountContext(workosUserID: "user_a", workspaceID: workspaceID)
            let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
            _ = try await service.prepare(accountID: "user_a")
            try await service.createPIN(accountID: "user_a", workspaceID: workspaceID, pin: "004286")
            let id = BrowserModule.descriptor.id
            let entry = try #require(AppModules.shippedEntries().first { $0.descriptor.id == id })
            let host = ModuleHost(registry: try ModuleRegistry([entry]))
            self.host = host
            await host.start(in: ShellModuleWorkspace(rootURL: root, accountID: "user_a", workspaceID: workspaceID))
            #expect(await browserWait { host.health(id) == .ready })
            module = try #require(host.module(id) as? BrowserModule)
            await host.open(id)
            let session = try #require(host.session(for: id))
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: module.makeRootView(session: session))
            window.makeKeyAndVisible()
        }

        func close() async throws {
            window.isHidden = true
            window.rootViewController = nil
            await host.stopAll()
            server.stop()
            try await BrowserModule.cleanupExternalData(account)
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test(.timeLimit(.minutes(1))) func anAgentReadsClicksGoesBackTypesAndTakesAPicture() async throws {
        let shown = try await Shown()
        let actions = shown.module.actions
        let one = shown.server.url("/one"), two = shown.server.url("/two")

        // A first run's blank tab, at the home screen.
        let first = try await actions.navigate(NavigateTab.Input(url: one))
        #expect(first == PageSummary(tabID: first.tabID, url: one, title: "Page one"))

        let page = try await actions.readPage(ReadPage.Input())
        #expect(page.text.contains("Page one"))
        #expect(page.elements == [ReadPage.Element(ref: 1, kind: .link, label: "Go to page two", href: two.absoluteString)])

        #expect(try await actions.click(ClickElement.Input(ref: 1)) == PageSummary(tabID: first.tabID, url: two, title: "Page two"))
        #expect(try await actions.goBack(GoBack.Input()) == PageSummary(tabID: first.tabID, url: one, title: "Page one"))
        await #expect(throws: BrowserActionFailure.nothingToGoBackTo) { try await actions.goBack(GoBack.Input()) }

        let form = try await actions.navigate(NavigateTab.Input(url: shown.server.url("/form")))
        #expect(form.title == "Form")
        let sent = try await actions.typeText(TypeText.Input(selector: "input", text: "two words", submit: true))
        #expect(sent == PageSummary(tabID: first.tabID, url: URL(string: one.absoluteString + "?q=two+words"), title: "Page one"))

        let picture = try await actions.screenshot(ScreenshotPage.Input())
        #expect(picture.width == 750)
        #expect(picture.height > 750, "The page uses the whole upright screen")
        let source = try #require(CGImageSourceCreateWithData(picture.data as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 750)
        try await shown.close()
    }

    /// Another tab's web view comes into the window before it is used, and a page let go for memory is loaded again.
    @Test(.timeLimit(.minutes(1))) func anActionOnAnotherTabBringsItsPageOnScreen() async throws {
        let shown = try await Shown()
        let actions = shown.module.actions
        let first = try await actions.navigate(NavigateTab.Input(url: shown.server.url("/one")))
        let model = try #require(shown.module.screen.current)
        model.openTab()
        let second = try await actions.navigate(NavigateTab.Input(url: shown.server.url("/two")))
        #expect(second.tabID != first.tabID)
        await shown.host.deliver(.didReceiveMemoryWarning)
        #expect(model.tabs.first?.page == nil)

        let picture = try await actions.screenshot(ScreenshotPage.Input(tabID: first.tabID, width: 300))
        #expect(picture.title == "Page one")
        #expect(picture.width == 300)
        #expect(model.selectedTabID == first.tabID)
        #expect(try await actions.readPage(ReadPage.Input(tabID: second.tabID)).title == "Page two")
        #expect(try await actions.listTabs(ListTabs.Input()).tabs.map(\.selected) == [false, true])
        try await shown.close()
    }

    @Test(.timeLimit(.minutes(1))) func aPageHalfLoadedIsReadAndOneFailedOrOffScreenIsRefused() async throws {
        let shown = try await Shown()
        let limits = BrowserActions.Limits(load: .seconds(2), onScreen: .milliseconds(500))
        let actions = BrowserActions(screen: shown.module.screen, shell: shown.module.context.shell, tabWriter: shown.module.tabWriter, searchEngine: shown.module.searchEngine, limits: limits)

        // Its server sends half the page and holds the rest for 20 seconds.
        _ = try await actions.navigate(NavigateTab.Input(url: shown.server.url("/slow")))
        #expect(try await actions.readPage(ReadPage.Input()).text.contains("Slow page"))

        // Nothing listens there.
        let closed = try #require(URL(string: "http://127.0.0.1:1/"))
        await #expect(throws: BrowserActionFailure.pageNotLoaded) { try await actions.navigate(NavigateTab.Input(url: closed)) }
        await #expect(throws: BrowserActionFailure.pageNotLoaded) { try await actions.readPage(ReadPage.Input()) }

        // What the PIN lock does: the shell's screens leave the window.
        _ = try await actions.navigate(NavigateTab.Input(url: shown.server.url("/one")))
        shown.window.rootViewController = UIViewController()
        await #expect(throws: BrowserActionFailure.pageNotOnScreen) { try await actions.readPage(ReadPage.Input()) }
        try await shown.close()
    }
}
