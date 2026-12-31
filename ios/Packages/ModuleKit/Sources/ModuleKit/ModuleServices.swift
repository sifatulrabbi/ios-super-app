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
    /// Calls a capability by its ID, with the contract's `Input` and `Output` as JSON (Swift's synthesized `Codable` shape),
    /// for a caller that gets the ID and the input from outside the app and so has no contract type: the Terminal, for the
    /// in-app agent. Code that knows the contract calls `perform`.
    ///
    /// Throws `unavailable` when nothing provides `id`, `DecodingError` when `input` isn't the contract's `Input`, and
    /// whatever the handler throws. It checks nothing else: which IDs an outside caller may use is the calling module's
    /// decision, made before this call.
    func performJSON(_ id: CapabilityID, input: Data) async throws -> Data
}

public extension CapabilityBus {
    /// A bus without a JSON path (a test's fake) provides nothing through it. The shell's own bus implements it.
    func performJSON(_ id: CapabilityID, input: Data) async throws -> Data {
        throw CapabilityError.unavailable(id)
    }
}

// MARK: Shell interaction

/// The few shell controls a module may use. Calls from a module that is no longer running are ignored.
public struct ShellInteraction: Sendable {
    private let setBadgeAction: @MainActor @Sendable (Int?) -> Void
    private let returnHomeAction: @MainActor @Sendable () -> Void
    private let setActivityTitleAction: @MainActor @Sendable (String?) -> Void
    private let openAction: @MainActor @Sendable (String?) async -> ModuleSession?

    /// The shell's navigation bar is not here: a screen sets its bar buttons, Back, and forward from its view (see
    /// `shellBarButtons`, `shellBack`, `shellForward`), and no module can hide the bar.
    public init(
        setBadge: @escaping @MainActor @Sendable (Int?) -> Void,
        returnHome: @escaping @MainActor @Sendable () -> Void,
        setActivityTitle: @escaping @MainActor @Sendable (String?) -> Void = { _ in },
        open: @escaping @MainActor @Sendable (String?) async -> ModuleSession? = { _ in nil }
    ) {
        setBadgeAction = setBadge
        returnHomeAction = returnHome
        setActivityTitleAction = setActivityTitle
        openAction = open
    }

    /// Shows a count on the module's Home tile; nil or zero clears it.
    @MainActor public func setBadge(_ count: Int?) { setBadgeAction(count) }

    /// Closes the module's screen if it is showing.
    @MainActor public func returnHome() { returnHomeAction() }

    /// A short description of what the open session is doing, shown in Recents; nil clears it.
    @MainActor public func setActivityTitle(_ title: String?) { setActivityTitleAction(title) }

    /// Brings this module's own screen forward, over whatever shows (another module, a shell screen), at `destination`
    /// when the module accepts it (`ShellModuleRouting`), otherwise at its root. It ends in the same step as the shell's
    /// one route (`ModuleHost.route(to:destination:)`, which notification taps take), so the shell decides and nothing
    /// reaches into another module's screen: to show another module, call its capability, and that module shows itself
    /// (Browser's OpenURL does).
    ///
    /// Returns the session now showing, so the module can get that session's model (`SessionScreenModel.model(for:)`) and
    /// act on the screen the user is about to see; nil when the shell couldn't show it (this run has ended, the module
    /// isn't ready yet, as inside its own `start()`, or the session couldn't be opened). It reuses the open session, so the screen's model stays. Call it only in answer to
    /// something that asked to show the module (a capability whose contract says it shows), never on your own: the user
    /// didn't ask to be taken away from what they were doing.
    @discardableResult
    @MainActor public func open(destination: String? = nil) async -> ModuleSession? { await openAction(destination) }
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
