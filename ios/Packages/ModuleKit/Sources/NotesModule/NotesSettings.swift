import Foundation
import ModuleKit

/// Notes' typed, shell-owned settings. The format version lives here and nowhere else (not on the descriptor).
///
/// There is one sort order: the list's sort control and Settings > Notes both write `sortOrder`, and the list follows it.
/// Both write through `ModuleSettings.update`, which runs one read-change-save at a time, so quick changes from either
/// screen are all kept.
///
/// Version 1 is the first, so nothing older exists: Notes keeps the protocol's default `migrate(from:payload:)`, which
/// throws for every version. To change the encoded shape: bump `schemaVersion` by one and implement `migrate` with the step
/// from the previous version. The step decodes a frozen copy of the old shape and encodes a frozen copy of the next one,
/// never `Value`, which keeps changing. Version 1's shape is `{"showPreview": Bool, "sortOrder": "updated" | "title"}`
/// (pinned by `NotesSettingsTests`); renaming a `NoteSort` case changes it too.
public enum NotesSettings: ModuleSettingsDefinition {
    public struct Value: Codable, Sendable, Equatable {
        /// How the list is ordered.
        public var sortOrder: NoteSort
        /// Whether each row shows a line of the note's text under its title.
        public var showPreview: Bool

        public init(sortOrder: NoteSort, showPreview: Bool) {
            self.sortOrder = sortOrder
            self.showPreview = showPreview
        }
    }

    /// Last changed first, as before settings existed, with previews on, as most notes apps show them.
    public static let defaultValue = Value(sortOrder: .updated, showPreview: true)
    public static let schemaVersion = 1

    /// What either screen says when the saved settings can't be read. Never the error itself.
    static let unreadableMessage = "Could not read Notes settings."
}
