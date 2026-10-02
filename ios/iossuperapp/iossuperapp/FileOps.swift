import Foundation

/// One step that changes the disk, or a named point between such steps. It is what `FileOps.beforeStep` sees.
/// Paths are `URL.path`, so a folder URL with a trailing slash and the same folder without one record the same step.
nonisolated enum FileStep: Equatable, Sendable, CustomStringConvertible {
    case moveItem(from: String, to: String)
    case copyItem(from: String, to: String)
    case removeItem(String)
    case createDirectory(String)
    case setAttributes(String)
    case replaceItem(String, with: String)
    case write(String)
    case checkpoint(String)

    /// Short form for logs and test failures: the operation and the last path components.
    var description: String {
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        switch self {
        case let .moveItem(from, to): return "moveItem \(name(from)) -> \(name(to))"
        case let .copyItem(from, to): return "copyItem \(name(from)) -> \(name(to))"
        case let .removeItem(path): return "removeItem \(name(path))"
        case let .createDirectory(path): return "createDirectory \(name(path))"
        case let .setAttributes(path): return "setAttributes \(name(path))"
        case let .replaceItem(original, new): return "replaceItem \(name(original)) with \(name(new))"
        case let .write(path): return "write \(name(path))"
        case let .checkpoint(label): return "checkpoint \(label)"
        }
    }
}

/// The file operations the shell's marked-name conventions use (`.erasing-`, `.clearing-`/`.deleted-`, `.migrating-`,
/// the backup `.tmp`, and the restore's `.restoring` and `shell.broken-`), behind one seam so a test can stop the app at
/// any step (ISA-36).
///
/// Every operation always runs on `FileManager.default` (or `Data.write`) with the caller's own arguments; the method
/// names and labels match `FileManager`, so moving a call site over is a pure substitution. The only thing a test changes
/// is `beforeStep`, which runs before every operation that changes the disk and before every `checkpoint`. Throwing from
/// it stops that step before it has any effect. `.live` lets everything through, so production behaves exactly as the
/// direct calls do.
///
/// Reads (`fileExists`, `contentsOfDirectory`) are not steps: they never reach `beforeStep` and always tell the truth.
nonisolated struct FileOps: Sendable {
    /// Runs before each step. Throwing stops the step with no effect on disk.
    let beforeStep: @Sendable (FileStep) throws -> Void

    init(beforeStep: @escaping @Sendable (FileStep) throws -> Void = { _ in }) {
        self.beforeStep = beforeStep
    }

    /// Lets every step through to `FileManager.default`.
    static let live = FileOps()

    func fileExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    func contentsOfDirectory(atPath path: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: path)
    }

    func moveItem(at source: URL, to destination: URL) throws {
        try beforeStep(.moveItem(from: source.path, to: destination.path))
        try FileManager.default.moveItem(at: source, to: destination)
    }

    func copyItem(at source: URL, to destination: URL) throws {
        try beforeStep(.copyItem(from: source.path, to: destination.path))
        try FileManager.default.copyItem(at: source, to: destination)
    }

    func removeItem(at url: URL) throws {
        try beforeStep(.removeItem(url.path))
        try FileManager.default.removeItem(at: url)
    }

    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes: [FileAttributeKey: Any]? = nil) throws {
        try beforeStep(.createDirectory(url.path))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
    }

    func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        try beforeStep(.setAttributes(path))
        try FileManager.default.setAttributes(attributes, ofItemAtPath: path)
    }

    @discardableResult
    func replaceItemAt(_ originalItemURL: URL, withItemAt newItemURL: URL) throws -> URL? {
        try beforeStep(.replaceItem(originalItemURL.path, with: newItemURL.path))
        return try FileManager.default.replaceItemAt(originalItemURL, withItemAt: newItemURL)
    }

    /// `data.write(to:options:)`, for the marker files written with `.atomic`.
    func write(_ data: Data, to url: URL, options: Data.WritingOptions = []) throws {
        try beforeStep(.write(url.path))
        try data.write(to: url, options: options)
    }

    /// A named point between two steps, such as between a rename and the database write that follows it. Does nothing
    /// live; a test can stop the app here.
    func checkpoint(_ label: String) throws {
        try beforeStep(.checkpoint(label))
    }
}
