import Foundation
import Synchronization
import ModuleKit

/// One start-to-stop run of one module instance. Capabilities and shell calls made in a run's name end when the run closes.
/// The module's lane closes it inside its own serial operation, before `stop()`, so the next run can never overlap it.
final class ModuleRun: Sendable {
    let moduleID: ModuleID
    private let closed = Mutex(false)

    init(moduleID: ModuleID) { self.moduleID = moduleID }

    var isClosed: Bool { closed.withLock { $0 } }
    func markClosed() { closed.withLock { $0 = true } }
}

/// The shell's capability table. Each registration belongs to one run and disappears when that run closes.
actor CapabilityRouter {
    typealias Handler = @Sendable (any Sendable) async throws -> any Sendable

    private var registrations: [CapabilityID: (run: ModuleRun, handler: Handler)] = [:]

    func register(_ id: CapabilityID, run: ModuleRun, handler: @escaping Handler) throws {
        guard !run.isClosed else { throw CapabilityError.registrationClosed }
        guard registrations[id] == nil else { throw CapabilityError.conflict(id) }
        registrations[id] = (run, handler)
    }

    /// Closes `run` and removes everything it registered.
    func close(_ run: ModuleRun) {
        run.markClosed()
        registrations = registrations.filter { $0.value.run !== run }
    }

    func handler(for id: CapabilityID) throws -> Handler {
        guard let registration = registrations[id] else { throw CapabilityError.unavailable(id) }
        return registration.handler
    }

    func registeredIDs() -> Set<CapabilityID> { Set(registrations.keys) }
}

/// The bus a module sees: it registers in the name of its own run only.
struct RunCapabilityBus: CapabilityBus {
    let router: CapabilityRouter
    let run: ModuleRun

    func register<A: ModuleAction>(_ action: A.Type, handler: @escaping @Sendable (A.Input) async throws -> A.Output) async throws {
        try await router.register(A.id, run: run) { input in
            guard let typed = input as? A.Input else { throw CapabilityError.contractMismatch(A.id) }
            return try await handler(typed)
        }
    }

    func perform<A: ModuleAction>(_ action: A.Type, input: A.Input) async throws -> A.Output {
        // Fetch the handler, then call it outside the router so a slow provider never blocks other calls.
        let handler = try await router.handler(for: A.id)
        guard let output = try await handler(input) as? A.Output else { throw CapabilityError.contractMismatch(A.id) }
        return output
    }
}

/// Stands in until ISA-10 builds the real notification service.
struct UnavailableNotificationService: ModuleNotificationService {
    func deliver(_ notification: ModuleNotification) async throws { throw ShellServiceError.notAvailableYet }
}

/// Stands in until ISA-10 builds the real permission service.
struct UnavailablePermissionService: ModulePermissionService {
    func status(of permission: SystemPermission) async -> PermissionStatus { .notDetermined }
    func request(_ permission: SystemPermission) async throws -> PermissionStatus { throw ShellServiceError.notAvailableYet }
}
