import Foundation
import Synchronization
import ModuleKit
import ModuleHost

/// The app's diagnostic log: structured JSON lines in two rotating files, so it never grows past `2 × maxFileBytes`.
///
/// It holds no free text. Every field is typed: a category, a code built only from the shell's own enums and constants,
/// an optional module ID, and a workspace ID, each validated. Nothing a server, a module, or the user typed can reach the
/// file, so there is nothing to redact (a regex redactor was tried first and leaked JSON-quoted and camelCase secrets;
/// ISA-28 review). One actor writes, so lines never interleave.
actor DiagnosticLog {
    enum Level: String, Codable, Comparable, Sendable {
        case debug, info, warning, error

        private var rank: Int { [.debug, .info, .warning, .error].firstIndex(of: self)! }
        static func < (lhs: Level, rhs: Level) -> Bool { lhs.rank < rhs.rank }
    }

    enum Category: String, Codable, Sendable {
        case module, setup, session
    }

    /// A code the shell defines. There is no initializer from arbitrary text.
    struct Code: Equatable, Sendable {
        let rawValue: String

        private init(constant: String) { rawValue = constant }
        init(_ failure: ModuleFailure.Code) { rawValue = failure.rawValue }
        init(_ error: LocalSetupError) { rawValue = error.code }

        static let localSetupError = Code(constant: "local_setup_error")
        static let sessionProblem = Code(constant: "session_problem")
        static let restoreSucceeded = Code(constant: "shell_restore_succeeded")
        static let restoreFailed = Code(constant: "shell_restore_failed")
        /// A module's external cleanup threw, during an account erase or a Clear Data.
        static let externalCleanupFailed = Code(constant: "external_cleanup_failed")
        /// The erase or Clear Data stopped waiting for a module's external cleanup and cancelled it. It may still finish
        /// later, so this doesn't mean the cleanup never ran or that the data is still there.
        static let externalCleanupTimedOut = Code(constant: "external_cleanup_timed_out")
        /// Forgot PIN verified the code but the new PIN was not saved (or this session's account didn't match).
        static let pinRecoverySaveFailed = Code(constant: "pin_recovery_save_failed")

        init(_ problem: ModuleHost.ExternalCleanupProblem) {
            switch problem {
            case .failed: self = .externalCleanupFailed
            case .timedOut: self = .externalCleanupTimedOut
            }
        }

        /// The session check confirmed online that the session ended, and the account was signed out keeping its data.
        static let sessionEndedRefreshRejected = Code(constant: "session_ended_refresh_rejected")
        static let sessionEndedServerRejected = Code(constant: "session_ended_server_rejected")
        static let sessionEndedAccountChanged = Code(constant: "session_ended_account_changed")

        init(_ reason: SessionMonitor.EndReason) {
            switch reason {
            case .refreshRejected: self = .sessionEndedRefreshRejected
            case .serverRejected: self = .sessionEndedServerRejected
            case .accountChanged: self = .sessionEndedAccountChanged
            }
        }
    }

    struct Entry: Codable, Equatable, Sendable {
        var time: Int64
        var level: Level
        var category: Category
        var code: String
        /// The module the entry is about, when there is one.
        var moduleID: String?
        /// The account it happened in; entries without one are app-wide.
        var workspaceID: String?
    }

    private let directory: URL
    private let maxFileBytes: Int
    private let now: @Sendable () -> Int64

    init(directory: URL, maxFileBytes: Int = 256 * 1_024, now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }) {
        self.directory = directory
        self.maxFileBytes = maxFileBytes
        self.now = now
    }

    private var current: URL { directory.appendingPathComponent("log-0.jsonl") }
    private var previous: URL { directory.appendingPathComponent("log-1.jsonl") }

    /// Best effort: a log that can't be written must never break what it is logging.
    func record(_ level: Level, _ category: Category, _ code: Code, moduleID: ModuleID? = nil, workspaceID: String? = nil) {
        let entry = Entry(
            time: now(),
            level: level,
            category: category,
            code: code.rawValue,
            moduleID: moduleID.flatMap { $0.isValid ? $0.rawValue : nil },
            workspaceID: workspaceID.flatMap { ULID.isCanonical($0) ? $0 : nil }
        )
        guard var line = try? JSONEncoder().encode(entry) else { return }
        line.append(0x0A)
        let files = FileManager.default
        try? files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        // Read-write: the last byte is checked below, and a write-only handle can't read it.
        guard let handle = try? FileHandle(forUpdating: current) else {
            // Only a missing file is created here; any other failure to open skips the entry rather than replacing history.
            if !files.fileExists(atPath: current.path) {
                try? line.write(to: current, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            return
        }
        let size = (try? handle.seekToEnd()) ?? 0
        if size > 0, Int(size) + line.count > maxFileBytes {
            try? handle.close()
            try? files.removeItem(at: previous)
            try? files.moveItem(at: current, to: previous)
            try? line.write(to: current, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return
        }
        defer { try? handle.close() }
        // A crash mid-write can leave a line without its end; start on a fresh line so only that one entry is lost.
        if size > 0, (try? handle.seek(toOffset: size - 1)) != nil, let last = try? handle.read(upToCount: 1), last != Data([0x0A]) {
            line.insert(0x0A, at: 0)
        }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }

    /// How both callers of a module's external cleanup, the account erase and Clear Data, log one that didn't finish: a
    /// warning in the module category with the module ID and the outcome's code, nothing the module or its error said.
    /// `workspaceID` is nil for an erase (the account's entries are purged right after) and the account's for Clear Data,
    /// so it shows in that account's Diagnostics.
    func recordExternalCleanupProblem(_ problem: ModuleHost.ExternalCleanupProblem, moduleID: ModuleID, workspaceID: String?) {
        record(.warning, .module, Code(problem), moduleID: moduleID, workspaceID: workspaceID)
    }

    /// The last write queued by `post`. Each one waits for the one before, and a purge waits for all of them.
    private let posted = Mutex<Task<Void, Never>?>(nil)

    /// Queues a write for a caller that can't wait, such as the host's synchronous reports. Writes run in the order
    /// posted, and `purge` waits for every one posted before it, so an erased account's entry can never land after its
    /// purge (ISA-68 review).
    nonisolated func post(_ write: @escaping @Sendable (isolated DiagnosticLog) async -> Void) {
        posted.withLock { tail in
            let previous = tail
            tail = Task {
                await previous?.value
                await write(self)
            }
        }
    }

    /// Removes one account's entries, for erasing it: each file is rewritten without them. Lines that can't be read
    /// can't be attributed to anyone, so they are dropped too rather than kept on the chance they were this account's.
    /// Writes posted before it land first.
    func purge(workspaceID: String) async {
        await posted.withLock { $0 }?.value
        let decoder = JSONDecoder()
        for file in [previous, current] {
            guard let data = try? Data(contentsOf: file) else { continue }
            let kept = data.split(separator: 0x0A).filter { line in
                guard let entry = try? decoder.decode(Entry.self, from: Data(line)) else { return false }
                return entry.workspaceID != workspaceID
            }
            var rewritten = Data()
            for line in kept {
                rewritten.append(contentsOf: line)
                rewritten.append(0x0A)
            }
            try? rewritten.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// The newest entries at or above `minimumLevel` that are app-wide or belong to `workspaceID`, so one account's
    /// Diagnostics never shows another's. Unreadable lines are skipped, one at a time.
    func recent(minimumLevel: Level, limit: Int, workspaceID: String?) -> [Entry] {
        let decoder = JSONDecoder()
        let lines = [previous, current].flatMap { file -> [Data] in
            guard let data = try? Data(contentsOf: file) else { return [] }
            return data.split(separator: 0x0A).map { Data($0) }
        }
        return lines.reversed().lazy
            .compactMap { try? decoder.decode(Entry.self, from: $0) }
            .filter { $0.level >= minimumLevel && ($0.workspaceID == nil || $0.workspaceID == workspaceID) }
            .prefix(limit)
            .map { $0 }
    }
}
