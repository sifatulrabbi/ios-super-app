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
        context.logger.info("Fixture started")
    }

    public func stop() async {
        context.logger.info("Fixture stopped")
    }

    @MainActor public func makeRootView() -> AnyView {
        AnyView(FixtureView(model: FixtureViewModel(counter: counter)))
    }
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
    private(set) var count: Int
    private(set) var saveFailed = false

    init(counter: FixtureCounter) {
        self.counter = counter
        count = (try? counter.load()) ?? 0
    }

    func increment() {
        do {
            try counter.save(count + 1)
            count += 1
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }
}

struct FixtureView: View {
    @State var model: FixtureViewModel

    var body: some View {
        VStack(spacing: 20) {
            Text("Fixture module").font(.title.bold())
            Text("Count: \(model.count)")
                .font(.title2.monospacedDigit())
                .accessibilityIdentifier("fixtureCount")
            Button("Add one") { model.increment() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("fixtureIncrement")
            if model.saveFailed { Text("Could not save the count.").foregroundStyle(.red) }
            Text("Saved in this module's private storage.").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(28)
    }
}
