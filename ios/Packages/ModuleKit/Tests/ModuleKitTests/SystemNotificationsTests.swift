import Foundation
import Testing
import ModuleKit
@testable import ModuleHost

/// iOS delivery and permission prompts: in-app history never depends on them, and only a module in context prompts.
@MainActor struct SystemNotificationsTests {
    let workspaceID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    private func context(_ system: FakeSystemNotifications, inbox: MemoryNotificationInbox, run: ModuleRun? = nil) -> ModuleContext {
        ModuleContext.forTests(id: ModuleID("dev.one"), root: FileManager.default.temporaryDirectory, run: run, inbox: inbox, system: system)
    }

    @Test func withPermissionGrantedAnOptedInPostIsAlsoScheduledForThisAccount() async throws {
        let system = FakeSystemNotifications(status: .granted)
        let inbox = MemoryNotificationInbox()

        let id = try await context(system, inbox: inbox).notifications.post(ModuleNotification(title: "Done", body: "Export finished", alsoDeliverToSystem: true))

        #expect(inbox.records.map(\.id) == [id])
        #expect(system.scheduled == [.init(requestID: "\(workspaceID).\(id)", title: "Done", body: "Export finished", userInfo: ["workspaceID": workspaceID, "notificationID": id])])
    }

    @Test func deniedPermissionStillKeepsTheInAppEntryAndSchedulesNothing() async throws {
        let system = FakeSystemNotifications(status: .denied)
        let inbox = MemoryNotificationInbox()

        try await context(system, inbox: inbox).notifications.post(ModuleNotification(title: "Done", body: "", alsoDeliverToSystem: true))

        #expect(inbox.records.count == 1)
        #expect(system.scheduled.isEmpty)
    }

    @Test func postingNeverPromptsEvenWhenPermissionWasNeverAsked() async throws {
        let system = FakeSystemNotifications(status: .notDetermined)
        let inbox = MemoryNotificationInbox()

        try await context(system, inbox: inbox).notifications.post(ModuleNotification(title: "Done", body: "", alsoDeliverToSystem: true))

        #expect(system.prompts == 0)
        #expect(system.scheduled.isEmpty)
        #expect(inbox.records.count == 1)
    }

    @Test func withoutTheOptInNothingIsScheduledEvenWhenGranted() async throws {
        let system = FakeSystemNotifications(status: .granted)

        try await context(system, inbox: MemoryNotificationInbox()).notifications.post(ModuleNotification(title: "Quiet", body: ""))

        #expect(system.scheduled.isEmpty)
    }

    @Test func aFailedScheduleNeverFailsThePost() async throws {
        let system = FakeSystemNotifications(status: .granted)
        system.setFailSchedule(true)
        let inbox = MemoryNotificationInbox()

        let id = try await context(system, inbox: inbox).notifications.post(ModuleNotification(title: "Done", body: "", alsoDeliverToSystem: true))

        #expect(inbox.records.map(\.id) == [id])
    }

    /// Found in the ISA-25 review: the run was checked only before saving, so a module stopped (or a lock) during the save
    /// still raised an iOS alert.
    @Test func aModuleStoppedWhileItsEntryIsSavedGetsNoIOSAlert() async throws {
        let system = FakeSystemNotifications(status: .granted)
        let inbox = MemoryNotificationInbox()
        let held = Gate()
        inbox.holdNextAdd(until: held)
        let run = ModuleRun(moduleID: ModuleID("dev.one"))
        let notifications = context(system, inbox: inbox, run: run).notifications

        let posting = Task { try await notifications.post(ModuleNotification(title: "Late", body: "", alsoDeliverToSystem: true)) }
        await eventually { inbox.records.count == 1 }
        run.markClosed()
        held.open()
        _ = try await posting.value

        #expect(system.scheduled.isEmpty)
        #expect(inbox.records.count == 1, "The in-app entry asked for while running is kept")
    }

    /// Found in the ISA-32 review: the run was checked only before scheduling, so a module stopped while its alert was
    /// being scheduled (after the sign-out sweep had run) left that alert behind.
    @Test(.timeLimit(.minutes(1))) func aModuleStoppedWhileItsAlertIsScheduledLeavesNoAlertBehind() async throws {
        let system = FakeSystemNotifications(status: .granted)
        // Only that one alert goes; another one stays.
        try await system.schedule(requestID: "keep", title: "", body: "", userInfo: [:])
        let held = Gate()
        system.holdNextSchedule(until: held)
        let run = ModuleRun(moduleID: ModuleID("dev.one"))
        let notifications = context(system, inbox: MemoryNotificationInbox(), run: run).notifications

        let posting = Task { try await notifications.post(ModuleNotification(title: "Late", body: "", alsoDeliverToSystem: true)) }
        await eventually { system.scheduled.count == 2 }
        run.markClosed()
        held.open()
        _ = try await posting.value

        #expect(system.scheduled.map(\.requestID) == ["keep"])
    }

    @Test func aModuleAskingInContextPromptsOnceAndThenSeesTheAnswer() async throws {
        let system = FakeSystemNotifications(status: .notDetermined, answer: .denied)
        let permissions = context(system, inbox: MemoryNotificationInbox()).permissions
        #expect(await permissions.status(of: .notifications) == .notDetermined)

        #expect(try await permissions.request(.notifications) == .denied)
        #expect(try await permissions.request(.notifications) == .denied)

        #expect(system.prompts == 1, "iOS asks only once; after that the answer stands")
        #expect(await permissions.status(of: .notifications) == .denied)
    }

    @Test func aStoppedModuleCannotPrompt() async throws {
        let system = FakeSystemNotifications(status: .notDetermined)
        let run = ModuleRun(moduleID: ModuleID("dev.one"))
        let permissions = context(system, inbox: MemoryNotificationInbox(), run: run).permissions
        run.markClosed()

        await #expect(throws: PermissionError.runClosed) { try await permissions.request(.notifications) }
        #expect(system.prompts == 0)
    }

    @Test func aHostedModuleGetsTheHostsIOSDelivery() async throws {
        let system = FakeSystemNotifications(status: .granted)
        let log = ModuleLog()
        let host = ModuleHost(registry: try ModuleRegistry([.scripted(id: "dev.one", name: "One", log: log)]), systemNotifications: system, sleep: ManualTimer().sleep)
        let workspace = FakeWorkspace(enabled: ["dev.one"])
        await host.start(in: workspace)
        await eventually { host.health(ModuleID("dev.one")) == .ready }
        let context = try #require(log.context("dev.one"))

        let id = try await context.notifications.post(ModuleNotification(title: "Hi", body: "", alsoDeliverToSystem: true))

        #expect(system.scheduled.map(\.requestID) == ["\(workspace.account.workspaceID).\(id)"])
        #expect(await context.permissions.status(of: .notifications) == .granted)
    }
}
