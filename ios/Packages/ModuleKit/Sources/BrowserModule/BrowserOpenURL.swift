import Foundation
import ModuleKit
import BrowserContracts

extension BrowserModule {
    /// OpenURL's handler (ISA-76, ISA-57). It runs on the caller's task, hopping to the main actor, where the screen lives:
    ///
    /// 1. The input is checked first (`OpenURL.Input.validate()`), and a full tab list in the open screen is refused, so
    ///    nothing is shown for a call that can't succeed.
    /// 2. The shell shows the Browser on `tab:<new id>` (`ShellInteraction.open`), over whatever the user was on, and hands
    ///    back the session showing. A shell that can't (the run ended, the session couldn't open) makes it `unavailable`.
    /// 3. That session's model (the one the screen gets) reads its tabs, then opens the tab, selected unless a later
    ///    opening of the screen came meanwhile (the last call wins). A list found full only now (no screen was built
    ///    before) is still refused, with the Browser showing its selected tab.
    ///
    /// The selected tab's page is made at once; an overtaken call's tab gets its page when first selected. Either way its
    /// address is saved with the tab.
    @MainActor static func openURL(
        _ input: OpenURL.Input,
        screen: SessionScreenModel<BrowserScreenModel>,
        shell: ShellInteraction,
        makeTabID: () throws -> String = ULID.new
    ) async throws -> OpenURL.Output {
        try input.validate()
        if let open = screen.current {
            await open.load()
            if open.isFull { throw OpenURL.Failure.tabLimitReached }
        }
        guard let tabID = try? makeTabID() else { throw OpenURL.Failure.couldNotOpen }
        guard let session = await shell.open(destination: BrowserDestination.make(tabID: tabID)) else {
            throw CapabilityError.unavailable(OpenURL.id)
        }
        let model = screen.model(for: session)
        await model.load()
        try model.openTab(id: tabID, loading: input.url, opening: session.opening)
        return OpenURL.Output(tabID: tabID)
    }
}
