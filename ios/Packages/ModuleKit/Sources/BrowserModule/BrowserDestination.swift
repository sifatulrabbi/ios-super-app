import Foundation
import ModuleKit

/// `tab:<ulid>` opens the Browser on that tab (ISA-76). Only the shape is checked here (this runs on the main actor and
/// can't wait for the tabs); a tab that is gone leaves the Browser on the tab it shows (`BrowserScreenModel.follow`).
extension BrowserModule: ShellModuleRouting {
    @MainActor public func accepts(destination: String) -> Bool { BrowserDestination.tabID(from: destination) != nil }
}

/// The destination format the Browser routes: `tab:` then the tab's ULID.
enum BrowserDestination {
    static let prefix = "tab:"

    static func make(tabID: String) -> String { prefix + tabID }

    /// The canonical (uppercase) ID in `destination`, or nil when it isn't exactly `tab:` and a ULID. The ID's case is
    /// normalized here, at the boundary, per the repo's ULID rule; the prefix and everything else must match as is. Only
    /// ASCII is folded: a non-ASCII letter whose uppercase is a ULID character (`ſ` becomes `S`) is refused.
    static func tabID(from destination: String) -> String? {
        guard destination.hasPrefix(prefix) else { return nil }
        let raw = destination.dropFirst(prefix.count)
        guard raw.allSatisfy(\.isASCII) else { return nil }
        let id = raw.uppercased()
        return ULID.isCanonical(id) ? id : nil
    }
}
