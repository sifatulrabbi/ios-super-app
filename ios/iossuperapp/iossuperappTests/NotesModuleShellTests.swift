import Foundation
import GRDB
import Testing
import ModuleKit
import ModuleHost
import NotesModule
@testable import iossuperapp

/// Notes on the real shell: a real `ModuleHost`, the real `ShellModuleWorkspace`, real files. The notes file is read and
/// written here with GRDB directly, so these tests use only Notes' public entry and see exactly what is on disk.
@MainActor struct NotesModuleShellTests {
    static let workspaceA = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    static let workspaceB = "01BX5ZZKBKACTAV9WEVGEMMVRZ"
    let id = NotesModule.descriptor.id

    private func host() throws -> ModuleHost {
        ModuleHost(registry: try ModuleRegistry([ModuleEntry(descriptor: NotesModule.descriptor, storageMigration: NotesModule.storageMigration, cleanupExternalData: nil) { NotesModule(context: $0) }]))
    }

    private func workspace(_ root: URL, accountID: String, workspaceID: String) async throws -> ShellModuleWorkspace {
        let service = LocalAccountSetupService(rootURL: root, credentialStore: MemoryPINCredentials(), makeWorkspaceID: { workspaceID })
        _ = try await service.prepare(accountID: accountID)
        try await service.createPIN(accountID: accountID, workspaceID: workspaceID, pin: "004286")
        return ShellModuleWorkspace(rootURL: root, accountID: accountID, workspaceID: workspaceID)
    }

    private func modules(_ root: URL, _ workspaceID: String) -> URL {
        WorkspaceLayout.directory(root: root, workspaceID: workspaceID).appendingPathComponent("modules", isDirectory: true)
    }

    private func notesFile(_ root: URL, _ workspaceID: String) -> URL {
        modules(root, workspaceID).appendingPathComponent("core.notes/data-v1/notes.sqlite")
    }

    private func insertNote(_ file: URL, body: String) async throws {
        let queue = try DatabaseQueue(path: file.path)
        try await queue.write { db in
            try db.execute(sql: "INSERT INTO notes (id, body, created_at_ms, updated_at_ms) VALUES (?, ?, 1, 1)", arguments: [try ULID.new(), body])
        }
        try queue.close()
    }

    private func bodies(_ file: URL) async throws -> [String] {
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        return try await queue.read { db in try String.fetchAll(db, sql: "SELECT body FROM notes") }
    }

    private func waitForReady(_ host: ModuleHost) async -> Bool {
        for _ in 0..<3_000 {
            if host.health(id) == .ready { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return host.health(id) == .ready
    }

    /// Two accounts on one iPhone: each has its own notes file in its own workspace, and a note in one never shows in the
    /// other.
    @Test(.timeLimit(.minutes(1))) func eachAccountHasItsOwnNotesFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa69-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let accountA = try await workspace(root, accountID: "user_a", workspaceID: Self.workspaceA)
        let accountB = try await workspace(root, accountID: "user_b", workspaceID: Self.workspaceB)
        let host = try host()

        await host.start(in: accountA)
        #expect(await waitForReady(host))
        try await insertNote(notesFile(root, Self.workspaceA), body: "A's private note")
        await host.stopAll()

        await host.start(in: accountB)
        #expect(await waitForReady(host))
        #expect(try await bodies(notesFile(root, Self.workspaceB)).isEmpty)
        await host.stopAll()

        #expect(try await bodies(notesFile(root, Self.workspaceA)) == ["A's private note"])
    }

    /// Clear Data on the real workspace: Notes stops and closes its file, the shell removes the folder, and the module
    /// restarts on a new, empty file. No clearing folder, journal, or old file is left.
    @Test(.timeLimit(.minutes(1))) func clearDataRestartsNotesOnAnEmptyFileAndLeavesNothingBehind() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("isa69-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try await workspace(root, accountID: "user_a", workspaceID: Self.workspaceA)
        let host = try host()
        await host.start(in: account)
        #expect(await waitForReady(host))
        let file = notesFile(root, Self.workspaceA)
        try await insertNote(file, body: "Clear me")

        try await host.clearData(for: id)

        #expect(await waitForReady(host))
        #expect(try await bodies(file).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: modules(root, Self.workspaceA).path) == ["core.notes"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) == ["notes.sqlite"])
        await host.stopAll()
    }
}
