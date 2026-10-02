import Foundation

/// The app's diagnostic log: structured JSON lines in two rotating files, so it never grows past `2 × maxFileBytes`.
/// Messages are redacted before they are written, and codes and categories are reduced to a safe alphabet, so nothing a
/// module or a server says can carry a secret onto disk. One actor writes, so lines never interleave.
actor DiagnosticLog {
    enum Level: String, Codable, Comparable, Sendable {
        case debug, info, warning, error

        private var rank: Int { [.debug, .info, .warning, .error].firstIndex(of: self)! }
        static func < (lhs: Level, rhs: Level) -> Bool { lhs.rank < rhs.rank }
    }

    struct Entry: Codable, Equatable, Sendable {
        var time: Int64
        var level: Level
        var category: String
        var code: String
        var message: String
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
    func record(_ level: Level, category: String, code: String, message: String = "", workspaceID: String? = nil) {
        let entry = Entry(time: now(), level: level, category: ShellModuleWorkspace.safeCode(category), code: ShellModuleWorkspace.safeCode(code), message: Redactor.redact(message), workspaceID: workspaceID.map(ShellModuleWorkspace.safeCode))
        guard var line = try? JSONEncoder().encode(entry) else { return }
        line.append(0x0A)
        let files = FileManager.default
        try? files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let size = (try? files.attributesOfItem(atPath: current.path)[.size] as? Int) ?? 0
        if size + line.count > maxFileBytes {
            try? files.removeItem(at: previous)
            try? files.moveItem(at: current, to: previous)
        }
        if files.fileExists(atPath: current.path), let handle = try? FileHandle(forWritingTo: current) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: current, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// The newest entries at or above `minimumLevel`. Unreadable lines are skipped.
    func recent(minimumLevel: Level, limit: Int) -> [Entry] {
        let decoder = JSONDecoder()
        let lines = [previous, current].flatMap { file -> [Substring] in
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
            return text.split(separator: "\n")
        }
        return lines.reversed().lazy
            .compactMap { try? decoder.decode(Entry.self, from: Data($0.utf8)) }
            .filter { $0.level >= minimumLevel }
            .prefix(limit)
            .map { $0 }
    }
}
