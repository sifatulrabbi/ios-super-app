import Foundation
import Observation
import ModuleKit

/// One entry in an account's Notification Center.
public struct NotificationRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let moduleID: ModuleID
    public let title: String
    public let body: String
    public let destination: String?
    public let createdAtMilliseconds: Int64
    public var readAtMilliseconds: Int64?

    public var isRead: Bool { readAtMilliseconds != nil }

    public init(id: String, moduleID: ModuleID, title: String, body: String, destination: String?, createdAtMilliseconds: Int64, readAtMilliseconds: Int64?) {
        self.id = id
        self.moduleID = moduleID
        self.title = title
        self.body = body
        self.destination = destination
        self.createdAtMilliseconds = createdAtMilliseconds
        self.readAtMilliseconds = readAtMilliseconds
    }
}

/// The account's persisted Notification Center. There is no delete in V1: entries are kept, only their read state changes.
public protocol NotificationInbox: Sendable {
    func add(_ notification: ModuleNotification, from moduleID: ModuleID) async throws -> NotificationRecord
    /// Newest first.
    func recent(limit: Int) async throws -> [NotificationRecord]
    func setRead(_ read: Bool, id: String) async throws
    func unreadCount() async throws -> Int
}

/// What the Notifications screen and the fixed Home item show for the open workspace.
@MainActor @Observable public final class ShellNotifications {
    /// The screen shows this many newest entries; older ones stay stored.
    public static let shownLimit = 200

    public private(set) var entries: [NotificationRecord] = []
    public private(set) var unreadCount = 0
    /// Set when the inbox could not be read or changed; cleared by the next success.
    public private(set) var problem: String?

    private var inbox: (any NotificationInbox)?
    private var account: AccountContext?
    /// Only the newest refresh may publish, so a slow older read can't overwrite a newer one.
    private var generation = 0

    public init() {}

    public func setRead(_ read: Bool, id: String) async {
        guard let inbox else { return }
        do {
            try await inbox.setRead(read, id: id)
            await refresh()
        } catch {
            problem = "Could not update that notification."
        }
    }

    /// Returns at once; the first read runs on its own, so a slow inbox never holds up the workspace starting.
    func attach(_ inbox: (any NotificationInbox)?, account: AccountContext) {
        detach()
        self.inbox = inbox
        self.account = account
        Task { await refresh() }
    }

    func detach() {
        generation += 1
        inbox = nil
        account = nil
        entries = []
        unreadCount = 0
        problem = nil
    }

    /// A module posted into `account`'s inbox. Ignored once another account (or none) is open.
    func didPost(for account: AccountContext) async {
        guard account == self.account else { return }
        await refresh()
    }

    func refresh() async {
        guard let inbox else { return }
        generation += 1
        let mine = generation
        do {
            let entries = try await inbox.recent(limit: Self.shownLimit)
            let unread = try await inbox.unreadCount()
            guard mine == generation else { return }
            self.entries = entries
            unreadCount = unread
            problem = nil
        } catch {
            guard mine == generation else { return }
            problem = "Could not read notifications."
        }
    }
}

/// The notification service a module sees: it posts in the name of its own run only, into the account it started in.
struct RunNotificationService: ModuleNotificationService {
    let run: ModuleRun
    let inbox: (any NotificationInbox)?
    let account: AccountContext
    let onPosted: @MainActor @Sendable (AccountContext) async -> Void

    @discardableResult
    func post(_ notification: ModuleNotification) async throws -> String {
        try notification.validate()
        guard !run.isClosed else { throw NotificationError.runClosed }
        guard let inbox else { throw ShellServiceError.notAvailableYet }
        let record = try await inbox.add(notification, from: run.moduleID)
        await onPosted(account)
        return record.id
    }
}
