import CoreGraphics
import Foundation
import ModuleKit
import BrowserContracts

extension BrowserModule {
    /// Offers every capability but OpenURL. Called last in `start()`, with OpenURL.
    func registerActions(on bus: any CapabilityBus) async throws {
        let actions = actions
        try await bus.register(ListTabs.self) { try await actions.listTabs($0) }
        try await bus.register(SearchWeb.self) { try await actions.search($0) }
        try await bus.register(NavigateTab.self) { try await actions.navigate($0) }
        try await bus.register(GoBack.self) { try await actions.goBack($0) }
        try await bus.register(ReadPage.self) { try await actions.readPage($0) }
        try await bus.register(ScreenshotPage.self) { try await actions.screenshot($0) }
        try await bus.register(ClickElement.self) { try await actions.click($0) }
        try await bus.register(TypeText.self) { try await actions.typeText($0) }
    }
}

/// The handlers behind the agent's Browser capabilities (ISA-106). They run on the caller's task, on the main actor, where
/// the screen lives.
///
/// An action on a tab (navigate, go back, read, screenshot, click, type) goes in four steps:
///
/// 1. The input is checked and the tab found, so nothing is shown for a call that can't succeed.
/// 2. The shell shows the Browser on that tab, and the session's model selects it and makes its page, as OpenURL does.
/// 3. It waits for the page to be on screen, and (all but navigate) loaded. The page must still be on screen right before
///    step 4: a lock, or the user going elsewhere, during a wait ends the action.
/// 4. It acts, and one that may leave the page waits for the navigation it started.
///
/// These run one at a time, in the order they came: each needs its own tab on screen, so two at once would take it from
/// each other. A Browser stopped partway makes the action `unavailable`.
@MainActor final class BrowserActions {
    /// How long each wait may take. Tests pass shorter ones.
    struct Limits: Sendable {
        /// For a page's load.
        var load = Duration.seconds(15)
        /// For the page's view to come on screen, a moment after the shell shows the Browser.
        var onScreen = Duration.seconds(5)
        /// For an action's navigation to begin; with none by then, the page has settled.
        var settle = Duration.seconds(2)
        /// For the page to answer a script or a picture.
        var answer = Duration.seconds(10)
        var poll = Duration.milliseconds(50)
    }

    private let screen: SessionScreenModel<BrowserScreenModel>
    private let shell: ShellInteraction
    private let tabWriter: BrowserTabWriter
    private let searchEngine: BrowserSearchEngineSetting
    private let limits: Limits
    /// Ends when the last action asked for has.
    private var lastAction: Task<Void, Never>?

    /// Nonisolated, so the module's nonisolated `init` can build it.
    nonisolated init(screen: SessionScreenModel<BrowserScreenModel>, shell: ShellInteraction, tabWriter: BrowserTabWriter, searchEngine: BrowserSearchEngineSetting, limits: Limits) {
        self.screen = screen
        self.shell = shell
        self.tabWriter = tabWriter
        self.searchEngine = searchEngine
        self.limits = limits
    }

    // MARK: Tabs

    func listTabs(_ input: ListTabs.Input) async throws -> ListTabs.Output {
        ListTabs.Output(tabs: try await tabs(for: ListTabs.id))
    }

    /// OpenURL on the search's address, with its failures in this capability's words.
    func search(_ input: SearchWeb.Input) async throws -> SearchWeb.Output {
        try input.validate()
        let query = input.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = searchEngine.current.url(for: query) else { throw BrowserActionFailure.couldNotOpen }
        do {
            let opened = try await BrowserModule.openURL(OpenURL.Input(url: url), screen: screen, shell: shell)
            return SearchWeb.Output(tabID: opened.tabID, url: url)
        } catch let failure as OpenURL.Failure {
            switch failure {
            case .tabLimitReached: throw BrowserActionFailure.tabLimitReached
            // The words fit, but not once encoded in an address.
            case .urlTooLong: throw BrowserActionFailure.queryTooLong
            case .couldNotOpen, .unsupportedURL: throw BrowserActionFailure.couldNotOpen
            }
        } catch CapabilityError.unavailable {
            throw CapabilityError.unavailable(SearchWeb.id)
        }
    }

    // MARK: The page

    /// Doesn't wait for a load in progress first, since this one replaces it, unless it is the tab's first and nothing of it
    /// arrived yet (a saved tab not shown since the relaunch): the tab would lose that page, with nothing to go back to.
    func navigate(_ input: NavigateTab.Input) async throws -> NavigateTab.Output {
        try input.validate()
        return try await act(on: input.tabID, for: NavigateTab.id, needsPage: false) { target in
            // At home the page is on no screen.
            let wasAtHome = target.tab.isAtHome
            target.model.setAtHome(false, target.tab)
            do {
                _ = try await self.wait(self.limits.load) {
                    let page = try self.page(of: target)
                    return page.hasHistory || !page.state.isLoading || target.tab.failure != nil
                }
                _ = try await self.shownPage(of: target)
            } catch {
                if wasAtHome { target.model.setAtHome(true, target.tab) }
                throw error
            }
            let started = target.tab.navigationsStarted
            target.model.load(input.url, in: target.tab)
            try await self.settle(target, since: started)
            return target.summary
        }
    }

    /// Works after a failed load too, whose page never came: back is a way out of it, as for the user.
    func goBack(_ input: GoBack.Input) async throws -> GoBack.Output {
        try await act(on: input.tabID, for: GoBack.id) { target in
            _ = try await self.wait(self.limits.load) { try !self.page(of: target).state.isLoading || target.tab.failure != nil }
            let page = try await self.shownPage(of: target)
            guard page.state.canGoBack else { throw BrowserActionFailure.nothingToGoBackTo }
            let started = target.tab.navigationsStarted
            target.tab.goBack()
            try await self.settle(target, since: started)
            return target.summary
        }
    }

    func readPage(_ input: ReadPage.Input) async throws -> ReadPage.Output {
        try input.validate()
        return try await act(on: input.tabID, for: ReadPage.id) { target in
            struct Contents: Decodable {
                let url: String, title: String, text: String, textTruncated: Bool, elements: [ReadPage.Element]
            }
            let page = try await self.readyPage(of: target)
            let contents: Contents = try await self.run(BrowserPageScript.read, on: page, with: [
                "maxTextLength": input.maxTextLength ?? ReadPage.Input.defaultMaxTextLength,
                "maxElements": ReadPage.Output.maxElements,
                "readID": target.tab.beginRead(),
            ])
            return ReadPage.Output(
                tabID: target.tab.id, url: URL(string: contents.url), title: contents.title,
                text: contents.text, textTruncated: contents.textTruncated, elements: contents.elements
            )
        }
    }

    func screenshot(_ input: ScreenshotPage.Input) async throws -> ScreenshotPage.Output {
        try input.validate()
        return try await act(on: input.tabID, for: ScreenshotPage.id) { target in
            let page = try await self.readyPage(of: target)
            let image = try await self.answer(or: .snapshotFailed) { try await page.snapshot() }
            guard let snapshot = BrowserSnapshot(image, width: input.width ?? ScreenshotPage.Input.defaultWidth) else { throw BrowserActionFailure.snapshotFailed }
            let summary = target.summary
            return ScreenshotPage.Output(tabID: summary.tabID, url: summary.url, title: summary.title, width: snapshot.width, height: snapshot.height, data: snapshot.jpeg)
        }
    }

    func click(_ input: ClickElement.Input) async throws -> ClickElement.Output {
        try input.validate()
        return try await act(on: input.tabID, for: ClickElement.id) { target in
            try await self.change(target, with: BrowserPageScript.click, [
                "target": Self.target(ref: input.ref, selector: input.selector, text: input.text),
            ])
        }
    }

    func typeText(_ input: TypeText.Input) async throws -> TypeText.Output {
        try input.validate()
        return try await act(on: input.tabID, for: TypeText.id) { target in
            try await self.change(target, with: BrowserPageScript.type, [
                "target": Self.target(ref: input.ref, selector: input.selector),
                "text": input.text,
                "submit": input.submit ?? false,
            ])
        }
    }

    /// Runs a script that may lead to another page, then waits for the page to settle.
    private func change(_ target: Target, with script: String, _ arguments: [String: Any]) async throws -> PageSummary {
        struct Done: Decodable {}
        let page = try await readyPage(of: target)
        let started = target.tab.navigationsStarted
        let _: Done = try await run(script, on: page, with: arguments.merging([
            "readID": target.tab.lastRead,
            // In JavaScript's milliseconds. A page too busy to answer in time must not do it later, unasked and maybe unseen.
            "expires": Date.now.addingTimeInterval(limits.answer / .seconds(1)).timeIntervalSince1970 * 1_000,
        ]) { $1 })
        try await settle(target, since: started)
        return target.summary
    }

    /// Only what was given, since the script tells them apart by which is there.
    private static func target(ref: Int?, selector: String?, text: String? = nil) -> [String: Any] {
        if let ref { return ["ref": ref] }
        if let selector, !selector.allSatisfy(\.isWhitespace) { return ["selector": selector] }
        return ["text": text ?? ""]
    }

    // MARK: Finding and showing the tab

    /// The tab an action works on, once the Browser shows it.
    private struct Target {
        let capability: CapabilityID
        let model: BrowserScreenModel
        let tab: BrowserTab

        @MainActor var summary: PageSummary {
            PageSummary(tabID: tab.id, url: tab.shownURL, title: tab.state.title)
        }
    }

    /// Steps 1 and 2, then `work`, once every action asked for earlier has ended.
    private func act<Output: Sendable>(
        on requested: String?, for capability: CapabilityID, needsPage: Bool = true,
        _ work: @escaping @MainActor (Target) async throws -> Output
    ) async throws -> Output {
        let previous = lastAction
        let action = Task {
            await previous?.value
            try Task.checkCancellation()
            let known = try await self.find(requested, for: capability, needsPage: needsPage)
            guard let session = await self.shell.open(destination: known.map(BrowserDestination.make(tabID:))) else {
                throw CapabilityError.unavailable(capability)
            }
            let model = self.screen.model(for: session)
            await model.load()
            // With no tabs before this, the model's own first tab.
            guard let id = known ?? model.selectedTabID, let tab = model.bringForward(id: id, opening: session.opening) else {
                throw model.isClosed ? CapabilityError.unavailable(capability) : model.loadState == .unreadable ? BrowserActionFailure.tabsUnreadable : BrowserActionFailure.noSuchTab
            }
            do {
                return try await work(Target(capability: capability, model: model, tab: tab))
            } catch let failure as BrowserActionFailure {
                // A stop closes the page under a script or a picture, which then fails for that.
                throw model.isClosed ? CapabilityError.unavailable(capability) : failure
            }
        }
        lastAction = Task { _ = await action.result }
        return try await withTaskCancellationHandler { try await action.value } onCancel: { action.cancel() }
    }

    /// The tab's canonical ID; nil when none is selected because the Browser was never opened.
    private func find(_ requested: String?, for capability: CapabilityID, needsPage: Bool) async throws -> String? {
        let tabs = try await tabs(for: capability)
        let tab: ListTabs.Tab?
        if let requested {
            let id = BrowserDestination.tabID(from: BrowserDestination.make(tabID: requested))
            tab = tabs.first { $0.tabID == id }
            if tab == nil { throw BrowserActionFailure.noSuchTab }
        } else {
            tab = tabs.first(where: \.selected)
        }
        if needsPage, tab?.url == nil { throw BrowserActionFailure.noPageOpen }
        return tab?.tabID
    }

    /// The open screen's tabs, or the saved ones when no screen was built in this run.
    private func tabs(for capability: CapabilityID) async throws -> [ListTabs.Tab] {
        if let model = screen.current {
            await model.load()
            guard !model.isClosed else { throw CapabilityError.unavailable(capability) }
            guard model.loadState == .ready else { throw BrowserActionFailure.tabsUnreadable }
            return model.tabs.map { ListTabs.Tab(tabID: $0.id, title: $0.displayTitle, url: $0.shownURL, selected: $0.id == model.selectedTabID) }
        }
        do {
            let saved = try await tabWriter.savedTabs()
            // As the screen will: the first tab when the selected one is gone.
            let selectedID = saved.tabs.first { $0.id == saved.selectedID }?.id ?? saved.tabs.first?.id
            return saved.tabs.map { saved in
                let tab = BrowserTab(id: saved.id, url: saved.url, title: saved.title)
                return ListTabs.Tab(tabID: tab.id, title: tab.displayTitle, url: tab.shownURL, selected: tab.id == selectedID)
            }
        } catch BrowserTabRepositoryError.closed {
            throw CapabilityError.unavailable(capability)
        } catch {
            throw BrowserActionFailure.tabsUnreadable
        }
    }

    // MARK: Waiting for the page

    /// The tab's page once it is on screen. Seen there twice in a row: back from the background, the app is active for a
    /// moment before the PIN gate covers the page.
    private func shownPage(of target: Target) async throws -> any BrowserPage {
        var wasOnScreen = false
        let isShown = try await wait(limits.onScreen) {
            let isOnScreen = try self.page(of: target).isOnScreen
            defer { wasOnScreen = isOnScreen }
            return wasOnScreen && isOnScreen
        }
        guard isShown else { throw BrowserActionFailure.pageNotOnScreen }
        return try page(of: target)
    }

    /// Step 3. A page that is still loading at the limit is used anyway once its own document is there: many never
    /// finish, held up by an ad or a stream.
    private func readyPage(of target: Target) async throws -> any BrowserPage {
        _ = try await shownPage(of: target)
        let loaded = try await wait(limits.load) {
            let page = try self.page(of: target)
            if target.tab.failure != nil { throw BrowserActionFailure.pageNotLoaded }
            return !page.state.isLoading && page.state.url != nil
        }
        let page = try page(of: target)
        if !loaded {
            struct Progress: Decodable { let url: String, hasBody: Bool }
            let progress: Progress? = try? await run(BrowserPageScript.progress, on: page, with: [:])
            // Another address is the page before, with this one's server yet to answer.
            guard let progress, progress.hasBody, progress.url == page.state.url?.absoluteString else { throw BrowserActionFailure.pageNotLoaded }
        }
        // Again, since the waits above are long enough for a lock.
        return try await shownPage(of: target)
    }

    /// Step 4: waits for a navigation begun since the count was `started`, if one begins, and for its load. A load still
    /// going at the limit is left to go on.
    private func settle(_ target: Target, since started: Int) async throws {
        // Loading alone may be an earlier load, which can end before this navigation begins.
        _ = try await wait(limits.settle) {
            _ = try self.page(of: target)
            return target.tab.navigationsStarted > started
        }
        _ = try await wait(limits.load) { try !self.page(of: target).state.isLoading }
        if target.tab.failure != nil { throw BrowserActionFailure.pageNotLoaded }
    }

    /// The tab's live page, or why there is none.
    private func page(of target: Target) throws -> any BrowserPage {
        guard !target.model.isClosed, !target.model.pageUnavailable else { throw CapabilityError.unavailable(target.capability) }
        guard target.model.tabs.contains(where: { $0 === target.tab }) else { throw BrowserActionFailure.noSuchTab }
        if target.tab.isAtHome { throw BrowserActionFailure.noPageOpen }
        // Let go to free memory: the user went to other tabs.
        guard let page = target.tab.page else { throw BrowserActionFailure.pageNotOnScreen }
        return page
    }

    /// Whether `condition` came true within `limit`.
    private func wait(_ limit: Duration, until condition: () throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while try !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: limits.poll)
        }
        return true
    }

    // MARK: Asking the page

    private struct Refusal: Decodable { let failure: String? }

    /// Runs one of `BrowserPageScript`'s scripts and reads its answer.
    private func run<Answer: Decodable>(_ script: String, on page: any BrowserPage, with arguments: [String: Any]) async throws -> Answer {
        let json = Data(try await answer(or: .scriptFailed) { try await page.runScript(script, arguments: arguments) }.utf8)
        if let name = (try? JSONDecoder().decode(Refusal.self, from: json))?.failure {
            throw Self.scriptFailures.first { String(describing: $0) == name } ?? .scriptFailed
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: json) else { throw BrowserActionFailure.scriptFailed }
        return answer
    }

    /// The failures a script answers with, by name.
    private static let scriptFailures: [BrowserActionFailure] = [.noSuchElement, .invalidSelector, .elementDisabled, .elementNotEditable, .noSuchOption, .textNotAccepted]

    /// What `ask` answers, or `failure` when it throws or takes longer than `limits.answer`. A page that hangs never
    /// answers and can't be cancelled, so its call is left behind (it ends when the page closes), and later actions go on.
    private func answer<Answer>(or failure: BrowserActionFailure, _ ask: @escaping @MainActor () async throws -> Answer) async throws -> Answer {
        let limit = limits.answer
        return try await withCheckedThrowingContinuation { continuation in
            var waiting: CheckedContinuation<Answer, any Error>? = continuation
            let timer = Task { @MainActor in
                try? await Task.sleep(for: limit)
                waiting?.resume(throwing: failure)
                waiting = nil
            }
            Task { @MainActor in
                do {
                    let answer = try await ask()
                    waiting?.resume(returning: answer)
                } catch {
                    waiting?.resume(throwing: failure)
                }
                waiting = nil
                timer.cancel()
            }
        }
    }
}
