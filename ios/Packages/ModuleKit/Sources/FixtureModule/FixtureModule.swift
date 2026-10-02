import Foundation
import Observation
import Synchronization
import SwiftUI
import ModuleKit

/// Development-only module that proves the hosting contract. It is not a product module and is left out of Release builds.
public final class FixtureModule: ShellModule {
    public static let descriptor = ModuleDescriptor(
        id: ModuleID("dev.fixture"),
        displayName: "Fixture",
        systemImage: "testtube.2",
        releaseVersion: "1.0.0",
        storageSchemaVersion: 1,
        settingsSchemaVersion: 1,
        enabledByDefault: true
    )

    /// Lets tests drive the shell's startup paths through a real module.
    public final class StartScript: Sendable {
        public enum Behavior: String, Sendable {
            case succeed
            /// The first start throws; later starts succeed, so Retry recovers.
            case failOnce
            /// Never finishes on its own; ends only when cancelled.
            case hang
        }

        private let behavior: Behavior
        private let starts = Mutex(0)

        public init(_ behavior: Behavior) { self.behavior = behavior }

        fileprivate func run() async throws {
            let count = starts.withLock { $0 += 1; return $0 }
            switch behavior {
            case .succeed: return
            case .failOnce: if count == 1 { throw FixtureError.scriptedFailure }
            case .hang: try await Task.sleep(for: .seconds(86_400))
            }
        }
    }

    enum FixtureError: Error { case scriptedFailure, unreadableCounter }

    private let context: ModuleContext
    private let script: StartScript
    private let counter: FixtureCounter

    public init(context: ModuleContext, script: StartScript = StartScript(.succeed)) {
        self.context = context
        self.script = script
        counter = FixtureCounter(file: context.storage.rootURL.appendingPathComponent("counter.json"))
    }

    public func start() async throws {
        try await script.run()
        // Reading the counter proves the private root is usable before the module reports ready.
        _ = try counter.load()
        _ = try await context.settings.value(FixtureSettings.self)
        try await context.capabilities.register(FixtureEcho.self) { input in "Fixture heard: \(input)" }
        context.logger.info("Fixture started")
    }

    public func stop() async {
        context.logger.info("Fixture stopped")
    }

    @MainActor public func makeRootView(session: ModuleSession) -> AnyView {
        AnyView(FixtureView(model: FixtureViewModel(counter: counter, context: context), destination: session.destination))
    }
}

/// The fixture's notifications point at "count"; anything else is stale and opens the root.
extension FixtureModule: ShellModuleRouting {
    public static let countDestination = "count"
    @MainActor public func accepts(destination: String) -> Bool { destination == Self.countDestination }
}

extension FixtureModule: ShellModuleSettingsUI {
    @MainActor public func makeSettingsView() -> AnyView {
        AnyView(FixtureSettingsView(model: FixtureSettingsModel(context: context)))
    }
}

/// The fixture's typed, shell-owned setting: how much "Add" adds.
public enum FixtureSettings: ModuleSettingsDefinition {
    public struct Value: Codable, Sendable, Equatable {
        public var step: Int
        public init(step: Int) { self.step = step }
    }
    public static let defaultValue = Value(step: 1)
    public static let schemaVersion = 1
}

/// The fixture's capability contract. A real module would publish its contracts in a separate `<Name>Contracts` target.
public enum FixtureEcho: ModuleAction {
    public typealias Input = String
    public typealias Output = String
    public static let id = CapabilityID("fixture.echo")
}

/// The fixture's private data: one number in a JSON file inside its storage root.
struct FixtureCounter: Sendable {
    private struct Stored: Codable { var count: Int }
    let file: URL

    func load() throws -> Int {
        guard FileManager.default.fileExists(atPath: file.path) else { return 0 }
        guard let stored = try? JSONDecoder().decode(Stored.self, from: Data(contentsOf: file)) else { throw FixtureModule.FixtureError.unreadableCounter }
        return stored.count
    }

    func save(_ count: Int) throws {
        try JSONEncoder().encode(Stored(count: count)).write(to: file, options: [.atomic, .completeFileProtection])
    }
}

@MainActor @Observable final class FixtureViewModel {
    private let counter: FixtureCounter
    private let context: ModuleContext
    private(set) var count: Int
    private(set) var step = FixtureSettings.defaultValue.step
    private(set) var reply: String?
    private(set) var problem: String?

    init(counter: FixtureCounter, context: ModuleContext) {
        self.counter = counter
        self.context = context
        count = (try? counter.load()) ?? 0
    }

    func loadSettings() async {
        do { step = try await context.settings.value(FixtureSettings.self).step } catch { problem = "Could not read settings." }
    }

    private(set) var fullScreen = false

    func increment() {
        do {
            try counter.save(count + step)
            count += step
            problem = nil
            context.shell.setActivityTitle("Count: \(count)")
        } catch {
            problem = "Could not save the count."
        }
    }

    func toggleFullScreen() {
        fullScreen.toggle()
        context.shell.requestFullScreen(fullScreen)
    }

    func ping() async {
        do {
            reply = try await context.capabilities.perform(FixtureEcho.self, input: "ping \(count)")
        } catch {
            problem = "Ping failed: \(error)"
        }
    }

    func showBadge() { context.shell.setBadge(count) }
    func returnHome() { context.shell.returnHome() }

    /// Posts the current count into the account's Notification Center, and as an iOS alert too when `alert` is set and
    /// alerts were allowed.
    func notify(alert: Bool = false) async {
        do {
            try await context.notifications.post(ModuleNotification(title: "Fixture count", body: "The count is \(count).", destination: FixtureModule.countDestination, alsoDeliverToSystem: alert))
            problem = nil
        } catch {
            problem = "Could not post a notification."
        }
    }

    private(set) var alertsStatus: PermissionStatus?

    /// Asks for iOS alerts in context: the user tapped a button that needs them.
    func allowAlerts() async {
        do {
            alertsStatus = try await context.permissions.request(.notifications)
            problem = nil
        } catch {
            problem = "Could not ask for alerts."
        }
    }
}

struct FixtureView: View {
    @State var model: FixtureViewModel
    var destination: String?

    var body: some View {
        VStack(spacing: 18) {
            Text("Fixture module").font(.title.bold())
            if destination == FixtureModule.countDestination {
                Text("Opened from a notification").font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("fixtureOpenedFromNotification")
            }
            Text("Count: \(model.count)")
                .font(.title2.monospacedDigit())
                .accessibilityIdentifier("fixtureCount")
            Button("Add \(model.step)") { model.increment() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("fixtureIncrement")
            Button("Ping through the shell") { Task { await model.ping() } }
                .accessibilityIdentifier("fixturePing")
            if let reply = model.reply {
                Text(reply).accessibilityIdentifier("fixtureReply")
            }
            Button("Show count as badge") { model.showBadge() }
                .accessibilityIdentifier("fixtureBadge")
            Button("Notify") { Task { await model.notify() } }
                .accessibilityIdentifier("fixtureNotify")
            HStack {
                Button("Allow alerts") { Task { await model.allowAlerts() } }
                    .accessibilityIdentifier("fixtureAllowAlerts")
                Button("Notify with alert") { Task { await model.notify(alert: true) } }
                    .accessibilityIdentifier("fixtureNotifyWithAlert")
            }
            if let status = model.alertsStatus {
                Text("Alerts: \(String(describing: status))").accessibilityIdentifier("fixtureAlertsStatus")
            }
            Button("Back to Home") { model.returnHome() }
                .accessibilityIdentifier("fixtureHome")
            Button(model.fullScreen ? "Leave full screen" : "Full screen") { model.toggleFullScreen() }
                .accessibilityIdentifier("fixtureFullScreen")
            if let problem = model.problem { Text(problem).foregroundStyle(.red) }
            Text("Count is saved in this module's private storage. Change the step in Settings.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .task { await model.loadSettings() }
    }
}

@MainActor @Observable final class FixtureSettingsModel {
    private let context: ModuleContext
    private(set) var step = FixtureSettings.defaultValue.step
    private(set) var problem: String?

    init(context: ModuleContext) { self.context = context }

    func load() async {
        do { step = try await context.settings.value(FixtureSettings.self).step } catch { problem = "Could not read settings." }
    }

    func setCountsByTen(_ on: Bool) async {
        let next = on ? 10 : 1
        do {
            try await context.settings.set(FixtureSettings.Value(step: next), for: FixtureSettings.self)
            step = next
            problem = nil
        } catch {
            problem = "Could not save settings."
        }
    }
}

/// Shown inside the shell's Settings screen.
struct FixtureSettingsView: View {
    @State var model: FixtureSettingsModel

    var body: some View {
        Form {
            Toggle("Count by 10", isOn: Binding(get: { model.step == 10 }, set: { on in Task { await model.setCountsByTen(on) } }))
                .accessibilityIdentifier("fixtureCountByTen")
            if let problem = model.problem { Text(problem).foregroundStyle(.red) }
        }
        .navigationTitle("Fixture")
        .task { await model.load() }
    }
}
