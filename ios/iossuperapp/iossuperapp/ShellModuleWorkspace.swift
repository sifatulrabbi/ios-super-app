import Foundation
import GRDB
import ModuleKit
import ModuleHost

/// The unlocked workspace as the module host sees it: enabled state from `shell.sqlite`, and private module folders under the workspace.
/// Built only after `openWorkspace` succeeded, which validated the workspace and ran the shell migrations.
nonisolated struct ShellModuleWorkspace: ModuleWorkspace {
    let account: AccountContext
    private let workspaceDirectory: URL

    init(rootURL: URL, accountID: String, workspaceID: String) {
        account = AccountContext(workosUserID: accountID, workspaceID: workspaceID)
        workspaceDirectory = WorkspaceLayout.directory(root: rootURL, workspaceID: workspaceID)
    }

    func enabledModules(among descriptors: [ModuleDescriptor]) async throws -> Set<ModuleID> {
        let database = workspaceDirectory.appendingPathComponent(WorkspaceLayout.shellDatabaseName)
        // GRDB creates a missing file, which would hide a damaged workspace behind an empty one.
        guard ULID.isCanonical(account.workspaceID), FileManager.default.fileExists(atPath: database.path) else { throw LocalSetupError.damagedWorkspace }
        var configuration = Configuration()
        configuration.readonly = true
        let saved = try await DatabaseQueue(path: database.path, configuration: configuration).read { db in
            try Dictionary(Row.fetchAll(db, sql: "SELECT module_id, enabled FROM module_state").map { (ModuleID($0["module_id"] as String), ($0["enabled"] as Int) == 1) }, uniquingKeysWith: { first, _ in first })
        }
        return Set(descriptors.filter { saved[$0.id] ?? $0.enabledByDefault }.map(\.id))
    }

    func storageRoot(for descriptor: ModuleDescriptor) async throws -> URL {
        guard descriptor.id.isValid, ULID.isCanonical(account.workspaceID) else { throw ModuleFailure(.storageUnavailable, message: "Invalid module or workspace ID") }
        let files = FileManager.default
        let moduleFolder = workspaceDirectory.appendingPathComponent("modules", isDirectory: true).appendingPathComponent(descriptor.id.rawValue, isDirectory: true)
        let current = "data-v\(descriptor.storageSchemaVersion)"
        let root = moduleFolder.appendingPathComponent(current, isDirectory: true)
        if files.fileExists(atPath: moduleFolder.path) {
            // Data in another schema folder needs a migration (ISA-8). Never start the module beside it, even when the current folder exists too.
            // Compare names exactly, so a zero-padded `data-v01` counts as another folder rather than as `data-v1`.
            let others = try files.contentsOfDirectory(atPath: moduleFolder.path)
                .filter { $0.wholeMatch(of: /data-v[0-9]+/) != nil && $0 != current }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            if let other = others.first {
                throw ModuleFailure(.storageUnavailable, message: "Found \(other); this build reads \(current)")
            }
        }
        for folder in [moduleFolder.deletingLastPathComponent(), moduleFolder, root] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        }
        return root
    }
}
