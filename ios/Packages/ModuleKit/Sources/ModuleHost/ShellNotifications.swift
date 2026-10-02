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
/// Each workspace hands out its own inbox holding only that account's entries, so isolation comes from the workspace, and
/// the port takes no account. Entry IDs are canonical uppercase ULIDs.
public protocol NotificationInbox: Sendable {
    func add(_ notification: ModuleNotification, from moduleID: ModuleID) async throws -> NotificationRecord
    /// The newest `limit` entries and the unread count across all entries, read together so they always agree.
    func snapshot(limit: Int) async throws -> NotificationSnapshot
    func setRead(_ read: Bool, id: String) async throws
    /// One entry, or nil when there is none with that ID in this account.
    func entry(id: String) async throws -> NotificationRecord?
}

public struct NotificationSnapshot: Sendable, Equatable {
    /// Newest first.
    public let entries: [NotificationRecord]
    public let unreadCount: Int

    public init(entries: [NotificationRecord], unreadCount: Int) {
        self.entries = entries
        self.unreadCount = unreadCount
    }
}

/// What the Notifications screen and the fixed Home item show for the open workspace.
@MainActor @Observable public final class ShellNotifications {
    /// The screen shows this many newest entries; older ones stay stored.
    public static let shownLimit = 200

    public private(set) var entries: [NotificationRecord] = []
    public private(set) var unreadCount = 0
    /// Set when the inbox could not be read or changed; cleared by the next success.
    public private(set) var problem: String?
    /// Why the shell showed this screen instead of what a tapped notification pointed at. The shell app sets it.
    public var notice: String?

    private var inbox: (any NotificationInbox)?
    private var account: AccountContext?
    /// Only the newest refresh may publish, so a slow older read can't overwrite a newer one. Detaching starts a new
    /// generation too, so a read still out when the workspace closes publishes nothing.
    private let generations = Generations()
    /// The latest background refresh, so tests can wait for it instead of sleeping.
    private(set) var refreshing: Task<Void, Never>?

    public init() {}

    public func setRead(_ read: Bool, id: String) async {
        guard let inbox else { return }
        let account = account
        do {
            try await inbox.setRead(read, id: id)
            await refresh()
        } catch {
            // A lock or account switch during the write must not show this on the next account's screen.
            guard account == self.account else { return }
            problem = "Could not update that notification."
        }
    }

    /// Returns at once; the first read runs on its own, so a slow inbox never holds up the workspace starting.
    func attach(_ inbox: (any NotificationInbox)?, account: AccountContext) {
        detach()
        self.inbox = inbox
        self.account = account
        refreshing = Task { await refresh() }
    }

    func detach() {
        _ = generations.next()
        inbox = nil
        account = nil
        entries = []
        unreadCount = 0
        problem = nil
        notice = nil
    }

    /// A module posted. Refreshes in the background, so posting never waits for the screen. A post that finished after an
    /// account switch just refreshes the current account's inbox, which is harmless.
    func didPost() {
        refreshing = Task { await refresh() }
    }

    func refresh() async {
        guard let inbox else { return }
        let operation = generations.next()
        do {
            let snapshot = try await inbox.snapshot(limit: Self.shownLimit)
            guard operation.isCurrent else { return }
            entries = snapshot.entries
            unreadCount = snapshot.unreadCount
            problem = nil
        } catch {
            guard operation.isCurrent else { return }
            problem = "Could not read notifications."
        }
    }
}

/// The notification service a module sees: it posts in the name of its own run only, into the inbox of the account it
/// started in. A post made after the run closed is refused; one already in flight when it closes still lands, because
/// it was asked for while the module ran and V1 has no delete to undo it.
struct RunNotificationService: ModuleNotificationService {
    let run: ModuleRun
    let inbox: (any NotificationInbox)?
    let workspaceID: String
    let system: any SystemNotifications
    let onPosted: @MainActor @Sendable () -> Void

    /// Saves the in-app entry first, always. iOS delivery is extra: only when the module opted in and permission was already
    /// granted, and its failure never fails the post. Posting never prompts. A module that stopped (or a workspace that
    /// was left) while the entry was being saved gets no iOS alert: the run is checked again right before scheduling,
    /// and once more after, since a stop during the schedule (whose sign-out alert sweep may already have run) would
    /// otherwise leave the alert behind.
    @discardableResult
    func post(_ notification: ModuleNotification) async throws -> String {
        guard !run.isClosed else { throw NotificationError.runClosed }
        try notification.validate()
        guard let inbox else { throw ShellServiceError.notAvailableYet }
        let record = try await inbox.add(notification, from: run.moduleID)
        await onPosted()
        if notification.alsoDeliverToSystem, await system.status() == .granted, !run.isClosed {
            let requestID = SystemNotificationRequest.id(workspaceID: workspaceID, notificationID: record.id)
            try? await system.schedule(
                requestID: requestID,
                title: record.title,
                body: record.body,
                userInfo: SystemNotificationRequest.userInfo(workspaceID: workspaceID, notificationID: record.id)
            )
            if run.isClosed { await system.remove(requestID: requestID) }
        }
        return record.id
    }
}
