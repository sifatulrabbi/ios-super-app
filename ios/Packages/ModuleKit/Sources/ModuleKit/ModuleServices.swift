import Foundation

// MARK: Capability bus

/// A capability's permanent name, such as `fixture.echo`.
public struct CapabilityID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// A typed contract one module provides and others call through the shell.
/// Put a contract another module needs in a small `<Name>Contracts` target, never in the implementing module.
public protocol ModuleAction: Sendable {
    associatedtype Input: Codable & Sendable
    associatedtype Output: Codable & Sendable
    static var id: CapabilityID { get }
}

public enum CapabilityError: Error, Equatable {
    /// Another running module already provides this capability.
    case conflict(CapabilityID)
    /// No running module provides this capability right now.
    case unavailable(CapabilityID)
    /// The registering instance's run is over (it failed, timed out, or was stopped), so it can no longer register.
    case registrationClosed
    /// Provider and caller disagree on the contract's types.
    case contractMismatch(CapabilityID)
}

/// Routes typed calls between modules. Registrations last as long as the module's current run.
public protocol CapabilityBus: Sendable {
    func register<A: ModuleAction>(_ action: A.Type, handler: @escaping @Sendable (A.Input) async throws -> A.Output) async throws
    func perform<A: ModuleAction>(_ action: A.Type, input: A.Input) async throws -> A.Output
}

// MARK: Shell interaction

/// The few shell controls a module may use. Calls from a module that is no longer running are ignored.
public struct ShellInteraction: Sendable {
    private let setBadgeAction: @MainActor @Sendable (Int?) -> Void
    private let returnHomeAction: @MainActor @Sendable () -> Void
    private let setActivityTitleAction: @MainActor @Sendable (String?) -> Void
    private let requestFullScreenAction: @MainActor @Sendable (Bool) -> Void

    public init(
        setBadge: @escaping @MainActor @Sendable (Int?) -> Void,
        returnHome: @escaping @MainActor @Sendable () -> Void,
        setActivityTitle: @escaping @MainActor @Sendable (String?) -> Void = { _ in },
        requestFullScreen: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }
    ) {
        setBadgeAction = setBadge
        returnHomeAction = returnHome
        setActivityTitleAction = setActivityTitle
        requestFullScreenAction = requestFullScreen
    }

    /// Shows a count on the module's Home tile; nil or zero clears it.
    @MainActor public func setBadge(_ count: Int?) { setBadgeAction(count) }

    /// Closes the module's screen if it is showing.
    @MainActor public func returnHome() { returnHomeAction() }

    /// A short description of what the open session is doing, shown in Recents; nil clears it.
    @MainActor public func setActivityTitle(_ title: String?) { setActivityTitleAction(title) }

    /// Asks the shell to hide its bar while the module's screen is showing. The shell keeps a small control to bring the
    /// bar back, and ends full screen whenever the module's screen closes.
    @MainActor public func requestFullScreen(_ on: Bool) { requestFullScreenAction(on) }
}

// MARK: Notifications and permissions

public enum ShellServiceError: Error, Equatable {
    /// The shell does not offer this service yet.
    case notAvailableYet
}

public struct ModuleNotification: Sendable, Equatable {
    public let title: String
    public let body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }
}

/// Asks the shell to record and deliver a notification for this module.
public protocol ModuleNotificationService: Sendable {
    func deliver(_ notification: ModuleNotification) async throws
}

/// A system permission a module may need. Add cases only when a real module needs one.
public enum SystemPermission: String, Sendable, CaseIterable {
    case notifications
}

public enum PermissionStatus: Sendable, Equatable {
    case notDetermined
    case granted
    case denied
}

/// The shell owns system permission prompts; modules ask through this service.
public protocol ModulePermissionService: Sendable {
    func status(of permission: SystemPermission) async -> PermissionStatus
    func request(_ permission: SystemPermission) async throws -> PermissionStatus
}
