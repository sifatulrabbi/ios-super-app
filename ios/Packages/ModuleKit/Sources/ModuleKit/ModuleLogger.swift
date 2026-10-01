import os

/// Per-module logging. Messages are private in the system log unless a debugger is attached, so they never show up in a shared sysdiagnose.
public struct ModuleLogger: Sendable {
    private let logger: Logger

    public init(subsystem: String, moduleID: ModuleID) {
        logger = Logger(subsystem: "\(subsystem).module.\(moduleID.rawValue)", category: "module")
    }

    public func info(_ message: String) { logger.info("\(message, privacy: .private)") }
    public func error(_ message: String) { logger.error("\(message, privacy: .private)") }
}
