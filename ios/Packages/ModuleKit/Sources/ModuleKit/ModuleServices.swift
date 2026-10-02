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
    private let isFullScreenRead: @MainActor @Sendable () -> Bool

    public init(
        setBadge: @escaping @MainActor @Sendable (Int?) -> Void,
        returnHome: @escaping @MainActor @Sendable () -> Void,
        setActivityTitle: @escaping @MainActor @Sendable (String?) -> Void = { _ in },
        requestFullScreen: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
        isFullScreen: @escaping @MainActor @Sendable () -> Bool = { false }
    ) {
        setBadgeAction = setBadge
        returnHomeAction = returnHome
        setActivityTitleAction = setActivityTitle
        requestFullScreenAction = requestFullScreen
        isFullScreenRead = isFullScreen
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

    /// Whether the shell is in full screen for this module's screen now. The shell also leaves full screen on its own (its
    /// handle, or the screen closing), so read this rather than keeping a copy; a copy in a screen model goes stale. Read
    /// in a SwiftUI body, it updates the view when it changes. False once the module's run has ended.
    @MainActor public var isFullScreen: Bool { isFullScreenRead() }
}

// MARK: Notifications and permissions

public enum ShellServiceError: Error, Equatable {
    /// The shell does not offer this service yet.
    case notAvailableYet
}

/// What a module asks the shell to put in the account's Notification Center. The shell adds the ID, module, and time.
public struct ModuleNotification: Sendable, Equatable {
    public static let maxTitleLength = 120
    public static let maxBodyLength = 1_000
    public static let maxDestinationLength = 256

    public let title: String
    public let body: String
    /// Where a tap should take the user inside the module. Opaque to the shell; the module validates it when opened.
    public let destination: String?
    /// Also show it as an iOS notification when permission was already granted. The shell never prompts for this; ask with
    /// `ModulePermissionService.request(.notifications)` first, in context. The in-app entry is made either way.
    public let alsoDeliverToSystem: Bool

    public init(title: String, body: String, destination: String? = nil, alsoDeliverToSystem: Bool = false) {
        self.title = title
        self.body = body
        self.destination = destination
        self.alsoDeliverToSystem = alsoDeliverToSystem
    }

    public func validate() throws(NotificationError) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, title.count <= Self.maxTitleLength else { throw .invalid("title must be 1–\(Self.maxTitleLength) characters") }
        guard body.count <= Self.maxBodyLength else { throw .invalid("body must be at most \(Self.maxBodyLength) characters") }
        if let destination, destination.isEmpty || destination.count > Self.maxDestinationLength {
            throw .invalid("destination must be 1–\(Self.maxDestinationLength) characters")
        }
    }
}

public enum NotificationError: Error, Equatable {
    case invalid(String)
    /// The module has stopped; a stopped instance can't post.
    case runClosed
}

/// Asks the shell to record a notification in the account's Notification Center. Returns its ID.
public protocol ModuleNotificationService: Sendable {
    @discardableResult func post(_ notification: ModuleNotification) async throws -> String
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

public enum PermissionError: Error, Equatable {
    /// The module has stopped; a stopped instance can't prompt.
    case runClosed
}

/// The shell owns system permission prompts; modules ask through this service, only when a real action needs it. The shell
/// refuses a stopped module but can't tell a user's tap from a call in `start()`, so asking in context is each module's
/// duty: call `request` from the action that needs the permission, never on launch.
public protocol ModulePermissionService: Sendable {
    func status(of permission: SystemPermission) async -> PermissionStatus
    func request(_ permission: SystemPermission) async throws -> PermissionStatus
}
