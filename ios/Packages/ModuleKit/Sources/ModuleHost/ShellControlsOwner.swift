import SwiftUI
import ModuleKit

public extension View {
    /// For the shell: marks everything this screen hands the navigation bar as coming from `owner`, so the bar can use
    /// only the screen on show. Put it on each screen, outside anything the module sets, with the key the screen is shown
    /// under.
    func shellControlsOwner(_ owner: some Hashable) -> some View {
        transformPreference(ShellControlsKey.self) { $0.owner = AnyHashable(owner) }
    }
}

public extension ShellControls {
    /// These controls if they came from `owner`, else none. While a screen slides out, or before a new screen has handed
    /// over its controls, the bar and Back get nothing rather than another screen's buttons or actions (ISA-86 review).
    func from(_ owner: some Hashable) -> ShellControls {
        self.owner == AnyHashable(owner) ? self : ShellControls()
    }
}
