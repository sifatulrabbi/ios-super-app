import Foundation
import ModuleKit
import Testing
@testable import iossuperapp

/// Account erase stopped at every step of the real production order, then relaunched (ISA-36 fault table, erase rows).
///
/// Unlike the hand-built crash states in `AccountEraseTests`, these tests let `CrashingFileOps` stop the app at each step
/// `eraseAccount` really takes, so a reorder of those steps fails a test. The steps on one counter: the rename to
/// `.erasing-<id>` (a file step), the checkpoint before the registry write in `finishErasure`, the Keychain removal (through
/// `KillAwarePINCredentials`), and the removal of the marked folder (a file step).
///
/// The invariant, checked after the next launch with fresh objects on the same root and the same PIN store (the Keychain
/// outlives the process):
/// - Account A is either fully erased (no folder, no registry or retry rows, no PIN verifier), or fully intact and usable.
/// - Which one depends only on whether the rename happened: the rename is the commit point, and from then on the next
///   launch finishes the erase.
/// - No `.erasing-` folder is left.
/// - Account B is never touched: its data, row, and PIN stay, and it signs in, unlocks, and opens. Never a damaged workspace.
///
/// Limits (see `CrashingFileOps`): reads tell the truth after the kill, and the registry's own setup in `openRegistry` (its
/// file protection and migrations, which change nothing on an existing registry) isn't a step.
struct AccountEraseCrashTests {
    /// Account A, the one erased.
    static let erased = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    /// Account B, the one kept.
    static let kept = "01BX5ZZKBKACTAV9WEVGEMMVRZ"
    static let pin = "004286"

    enum Outcome: String { case erased, intact }

    /// A root folder and the PIN store that goes with it.
    struct Device {
        let root: URL
        let credentials: MemoryPINCredentials
    }

    private func newRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("isa36-erase-\(UUID().uuidString)", isDirectory: true) }

    private func accounts(_ root: URL) -> URL { root.appendingPathComponent("Accounts", isDirectory: true) }

    private func registry(_ root: URL) -> URL { root.appendingPathComponent("global.sqlite") }

    private func erasingFolder(_ root: URL) -> URL { accounts(root).appendingPathComponent(".erasing-\(Self.erased)", isDirectory: true) }

    private func service(_ root: URL, credentials: any PINCredentialStoring, files: FileOps = .live, makeWorkspaceID: @escaping @Sendable () throws -> String = { try ULID.new() }) -> LocalAccountSetupService {
        LocalAccountSetupService(rootURL: root, credentialStore: credentials, pinHasher: UnlockTestHasher(), makeWorkspaceID: makeWorkspaceID, files: files)
    }

    /// Two ready accounts, each with module data; A also has a failed PIN attempt, so it has a retry row to erase. Built once
    /// per test and copied for each run; every database connection is closed by then, so a copy is a consistent snapshot.
    private func template() async throws -> Device {
        let device = Device(root: newRoot(), credentials: MemoryPINCredentials())
        for (accountID, workspaceID) in [("user_one", Self.erased), ("user_two", Self.kept)] {
            let setUp = service(device.root, credentials: device.credentials, makeWorkspaceID: { workspaceID })
            _ = try await setUp.prepare(accountID: accountID)
            try await setUp.createPIN(accountID: accountID, workspaceID: workspaceID, pin: Self.pin)
            let modules = WorkspaceLayout.directory(root: device.root, workspaceID: workspaceID).appendingPathComponent("modules/dev.fixture", isDirectory: true)
            try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
            try Data("data of \(accountID)".utf8).write(to: modules.appendingPathComponent("notes.txt"))
        }
        #expect(try await service(device.root, credentials: device.credentials).unlock(accountID: "user_one", workspaceID: Self.erased, pin: "999999") == .wrongPIN)
        #expect(try retryRows(device.root, Self.erased) == ["1"])
        return device
    }

    /// A copy of the root and of the PIN store.
    private func copy(_ template: Device) throws -> Device {
        let device = Device(root: newRoot(), credentials: MemoryPINCredentials())
        try FileManager.default.copyItem(at: template.root, to: device.root)
        for workspaceID in [Self.erased, Self.kept] {
            if let credential = try template.credentials.load(workspaceID: workspaceID) { try device.credentials.add(credential) }
        }
        return device
    }

    /// Erases A with every step, the Keychain removal included, on `crash`'s counter. What it returns is ignored: after a
    /// kill only the disk, the registry, and the PIN store count.
    private func erase(_ device: Device, _ crash: CrashingFileOps) async {
        let credentials = KillAwarePINCredentials(base: device.credentials, crash: crash)
        _ = try? await service(device.root, credentials: credentials, files: crash.files).eraseAccount(accountID: "user_one", workspaceID: Self.erased)
    }

    /// What a real next launch runs (`RootCoordinator`): A's session is already gone (sign-out clears it before the erase,
    /// and the picker clears a session bound to the erased account), so the first sweep really comes from the signed-out
    /// picker's `rememberedAccounts`, then B signs in: `prepare`, the PIN gate's `unlock`, and `openWorkspace`. The leading
    /// `rememberedAccount("user_one")` is a deliberate extra: it runs the same sweep first and checks A's lookup comes back
    /// empty. The first three calls each run the erase sweep.
    ///
    /// With a `crash`, its steps (the Keychain's included) count on that counter, and the launch stops after the first call
    /// during which the kill tripped: nothing more happens after a real kill. A throw is the launch dying too.
    private func launch(_ device: Device, crash: CrashingFileOps? = nil) async throws {
        let credentials: any PINCredentialStoring = crash.map { KillAwarePINCredentials(base: device.credentials, crash: $0) } ?? device.credentials
        let next = service(device.root, credentials: credentials, files: crash?.files ?? .live)
        let killed = { crash?.tripped ?? false }
        _ = try await next.rememberedAccount(accountID: "user_one")
        if killed() { return }
        _ = try await next.rememberedAccounts()
        if killed() { return }
        _ = try await next.prepare(accountID: "user_two")
        if killed() { return }
        _ = try await next.unlock(accountID: "user_two", workspaceID: Self.kept, pin: Self.pin)
        if killed() { return }
        try await next.openWorkspace(accountID: "user_two", workspaceID: Self.kept)
    }

    private func registryRows(_ root: URL, _ workspaceID: String) throws -> [String] {
        try SQL.strings(registry(root), "SELECT workos_user_id FROM local_accounts WHERE workspace_id = '\(workspaceID)'")
    }

    private func retryRows(_ root: URL, _ workspaceID: String) throws -> [String] {
        try SQL.strings(registry(root), "SELECT failed_attempts FROM pin_retry_state WHERE workspace_id = '\(workspaceID)'")
    }

    private func notes(_ root: URL, _ workspaceID: String) -> String? {
        let url = WorkspaceLayout.directory(root: root, workspaceID: workspaceID).appendingPathComponent("modules/dev.fixture/notes.txt")
        return (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func isErasingRename(_ step: FileStep) -> Bool {
        guard case let .moveItem(_, to) = step else { return false }
        return (to as NSString).lastPathComponent.hasPrefix(".erasing-")
    }

    private static func isRemoval(_ step: FileStep) -> Bool {
        guard case .removeItem = step else { return false }
        return true
    }

    /// The order of a clean erase, pinned: a reorder of the production steps must fail here first.
    static let cleanOrder = [
        "moveItem \(erased) -> .erasing-\(erased)",
        "checkpoint finishErasure.deleteRegistryRows",
        "checkpoint pin.remove",
        "removeItem .erasing-\(erased)",
    ]

    /// The invariant after a launch: A whole or gone, nothing left over, B untouched and usable. Signs A in again last
    /// when it was erased, which must start a fresh account.
    private func expectOutcome(_ device: Device, _ outcome: Outcome, _ run: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let comment = Comment(rawValue: "\(run): expected \(outcome)")
        let root = device.root
        let relaunched = service(root, credentials: device.credentials)
        #expect(try FileManager.default.contentsOfDirectory(atPath: accounts(root).path).sorted() == (outcome == .erased ? [Self.kept] : [Self.erased, Self.kept]), comment, sourceLocation: sourceLocation)

        // B, whatever happened to A.
        #expect(try registryRows(root, Self.kept) == ["user_two"], comment, sourceLocation: sourceLocation)
        #expect(try device.credentials.load(workspaceID: Self.kept) != nil, comment, sourceLocation: sourceLocation)
        #expect(notes(root, Self.kept) == "data of user_two", comment, sourceLocation: sourceLocation)
        #expect(try await relaunched.prepare(accountID: "user_two") == .existingPINRequired(workspaceID: Self.kept), comment, sourceLocation: sourceLocation)
        #expect(try await relaunched.unlock(accountID: "user_two", workspaceID: Self.kept, pin: Self.pin) == .unlocked, comment, sourceLocation: sourceLocation)
        try await relaunched.openWorkspace(accountID: "user_two", workspaceID: Self.kept)

        switch outcome {
        case .erased:
            #expect(try registryRows(root, Self.erased).isEmpty, comment, sourceLocation: sourceLocation)
            #expect(try retryRows(root, Self.erased).isEmpty, comment, sourceLocation: sourceLocation)
            #expect(try device.credentials.load(workspaceID: Self.erased) == nil, comment, sourceLocation: sourceLocation)
            #expect(try await relaunched.rememberedAccounts().map(\.workspaceID) == [Self.kept], comment, sourceLocation: sourceLocation)
            #expect(try await relaunched.rememberedAccount(accountID: "user_one") == nil, comment, sourceLocation: sourceLocation)
            let again = try await relaunched.prepare(accountID: "user_one")
            guard case .needsPIN(let workspaceID) = again else { Issue.record("\(run): signing A in again gave \(again)", sourceLocation: sourceLocation); return }
            #expect(workspaceID != Self.erased, comment, sourceLocation: sourceLocation)
        case .intact:
            #expect(try registryRows(root, Self.erased) == ["user_one"], comment, sourceLocation: sourceLocation)
            #expect(try retryRows(root, Self.erased) == ["1"], "The failed attempt is still counted", sourceLocation: sourceLocation)
            #expect(try device.credentials.load(workspaceID: Self.erased) != nil, comment, sourceLocation: sourceLocation)
            #expect(notes(root, Self.erased) == "data of user_one", comment, sourceLocation: sourceLocation)
            #expect(Set(try await relaunched.rememberedAccounts().map(\.workspaceID)) == [Self.erased, Self.kept], comment, sourceLocation: sourceLocation)
            #expect(try await relaunched.prepare(accountID: "user_one") == .existingPINRequired(workspaceID: Self.erased), comment, sourceLocation: sourceLocation)
            #expect(try await relaunched.unlock(accountID: "user_one", workspaceID: Self.erased, pin: Self.pin) == .unlocked, comment, sourceLocation: sourceLocation)
            try await relaunched.openWorkspace(accountID: "user_one", workspaceID: Self.erased)
        }
    }

    /// The exhaustive sweep, with fault table rows E0 (kill before the rename), E1 (after the rename, before the rows), E2
    /// (after the rows, before the Keychain) and E3 (after the Keychain, before the folder is removed). Right after each
    /// kill it also checks that the production order really leaves the state the table names.
    @Test(.timeLimit(.minutes(1)))
    func anEraseKilledAtAnyStepIsWholeOrFinishedAfterTheNextLaunch() async throws {
        let template = try await template()
        defer { try? FileManager.default.removeItem(at: template.root) }

        // A clean run numbers the steps and pins their order.
        let cleanRun = try copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRun.root) }
        let clean = CrashingFileOps()
        await erase(cleanRun, clean)
        #expect(clean.steps.map(\.description) == Self.cleanOrder)
        let renamed = try #require(clean.steps.firstIndex(where: Self.isErasingRename))

        for n in 0...clean.steps.count {
            let device = try copy(template)
            defer { try? FileManager.default.removeItem(at: device.root) }
            let crash = CrashingFileOps(killBefore: n)
            await erase(device, crash)
            let run = "killed before step \(n) (\(crash.blocked.first?.description ?? "none"))"
            #expect(crash.tripped == (n < clean.steps.count), Comment(rawValue: run))

            // The crash state, per the table: E0 is n = 0, E1 n = 1, E2 n = 2, E3 n = 3; n = 4 is a finished erase.
            let names = try FileManager.default.contentsOfDirectory(atPath: accounts(device.root).path).sorted()
            #expect(names == (n == 0 ? [Self.erased, Self.kept] : n < 4 ? [".erasing-\(Self.erased)", Self.kept] : [Self.kept]), Comment(rawValue: run))
            #expect(try registryRows(device.root, Self.erased) == (n <= 1 ? ["user_one"] : []), Comment(rawValue: run))
            #expect(try retryRows(device.root, Self.erased) == (n <= 1 ? ["1"] : []), Comment(rawValue: run))
            #expect((try device.credentials.load(workspaceID: Self.erased) != nil) == (n <= 2), Comment(rawValue: run))

            try await launch(device)

            try await expectOutcome(device, n > renamed ? .erased : .intact, run)
        }
    }

    /// The next launch can die too, at any of its own steps: the registry write, the Keychain removal, and the folder
    /// removal its sweep runs again. The launch after that still ends with A whole or gone and B untouched.
    @Test(.timeLimit(.minutes(1)))
    func aNextLaunchKilledAtAnyStepStillEndsWholeOrErased() async throws {
        let template = try await template()
        defer { try? FileManager.default.removeItem(at: template.root) }
        let cleanRun = try copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRun.root) }
        let clean = CrashingFileOps()
        await erase(cleanRun, clean)
        let renamed = try #require(clean.steps.firstIndex(where: Self.isErasingRename))

        for n in 0...clean.steps.count {
            // A clean next launch from this crash state numbers its steps.
            let probeDevice = try copy(template)
            defer { try? FileManager.default.removeItem(at: probeDevice.root) }
            await erase(probeDevice, CrashingFileOps(killBefore: n))
            let leftErasing = FileManager.default.fileExists(atPath: erasingFolder(probeDevice.root).path)
            let probe = CrashingFileOps()
            try await launch(probeDevice, crash: probe)
            // The seams this step added are really on the launch's path, and the launch takes no other step.
            let expected = leftErasing ? Array(Self.cleanOrder.dropFirst()) : []
            #expect(probe.steps.map(\.description) == expected, "n=\(n)")

            for m in 0...probe.steps.count {
                let device = try copy(template)
                defer { try? FileManager.default.removeItem(at: device.root) }
                await erase(device, CrashingFileOps(killBefore: n))
                let crash = CrashingFileOps(killBefore: m)
                try? await launch(device, crash: crash)

                try await launch(device)

                let run = "erase killed before step \(n), next launch killed before step \(m) (\(crash.blocked.first?.description ?? "none"))"
                try await expectOutcome(device, n > renamed ? .erased : .intact, run)
            }
        }
    }

    /// E4. `FileManager.removeItem` deletes a tree one entry at a time, deepest first, so a kill partway through leaves a
    /// partly emptied `.erasing-` folder. `CrashingFileOps` counts the removal as one all-or-nothing step, so this builds
    /// the partial states by hand on top of a real kill just before the removal (rows and PIN already gone, as the
    /// removal is the last step both in `eraseAccount` and in the sweep): for each k, the first k entries of a deepest-first
    /// order are deleted, down to an empty folder. The next launch removes what is left.
    @Test(.timeLimit(.minutes(1)))
    func aKillPartwayThroughRemovingTheMarkedFolderIsFinishedOnTheNextLaunch() async throws {
        let template = try await template()
        defer { try? FileManager.default.removeItem(at: template.root) }
        let cleanRun = try copy(template)
        defer { try? FileManager.default.removeItem(at: cleanRun.root) }
        let clean = CrashingFileOps()
        await erase(cleanRun, clean)
        let removal = try #require(clean.steps.firstIndex(where: Self.isRemoval))

        // The entries under the marked folder, deepest first, so each one is empty by the time it is removed.
        let probe = try copy(template)
        defer { try? FileManager.default.removeItem(at: probe.root) }
        await erase(probe, CrashingFileOps(killBefore: removal))
        let found = (FileManager.default.enumerator(atPath: erasingFolder(probe.root).path)?.allObjects as? [String]) ?? []
        let entries = found.sorted { ($0.split(separator: "/").count, $0) > ($1.split(separator: "/").count, $1) }
        #expect(entries.contains("shell.sqlite") && entries.contains("modules/dev.fixture/notes.txt"), "\(entries)")

        for k in 0...entries.count {
            let device = try copy(template)
            defer { try? FileManager.default.removeItem(at: device.root) }
            await erase(device, CrashingFileOps(killBefore: removal))
            for entry in entries.prefix(k) {
                try FileManager.default.removeItem(at: erasingFolder(device.root).appendingPathComponent(entry))
            }
            #expect(FileManager.default.fileExists(atPath: erasingFolder(device.root).path))

            try await launch(device)

            try await expectOutcome(device, .erased, "removal killed after \(k) of \(entries.count) entries")
        }
    }

    private struct RegistryWriteFailed: Error {}

    /// E5. The registry write fails after the rename (here it throws at the checkpoint right before the write, which is the
    /// same as GRDB failing the transaction: nothing of it lands). `eraseAccount` reports the failure, but the folder is
    /// already marked, so the next launch finishes the erase: the rename is the commit point.
    @Test(.timeLimit(.minutes(1)))
    func whenTheRegistryWriteFailsAfterTheRenameTheEraseThrowsAndTheNextLaunchFinishesIt() async throws {
        let template = try await template()
        defer { try? FileManager.default.removeItem(at: template.root) }
        let device = try copy(template)
        defer { try? FileManager.default.removeItem(at: device.root) }
        let failing = FileOps(beforeStep: { step in
            if step == .checkpoint("finishErasure.deleteRegistryRows") { throw RegistryWriteFailed() }
        })

        await #expect(throws: RegistryWriteFailed.self) {
            try await service(device.root, credentials: device.credentials, files: failing).eraseAccount(accountID: "user_one", workspaceID: Self.erased)
        }

        // Right after the failure: the folder is marked, and the rows and the PIN are all there.
        #expect(try FileManager.default.contentsOfDirectory(atPath: accounts(device.root).path).sorted() == [".erasing-\(Self.erased)", Self.kept])
        #expect(try registryRows(device.root, Self.erased) == ["user_one"])
        #expect(try device.credentials.load(workspaceID: Self.erased) != nil)

        try await launch(device)

        try await expectOutcome(device, .erased, "after E5")
    }
}
