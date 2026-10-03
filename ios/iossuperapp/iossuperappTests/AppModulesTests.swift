import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

struct AppModulesTests {
    /// `AppModules.registry()` stops the app on an invalid registry, so this test is what keeps a bad entry from shipping.
    @Test func theCompiledRegistryIsValid() throws {
        _ = try ModuleRegistry(AppModules.entries())
    }

    @Test func debugBuildsIncludeTheFixture() {
        #expect(AppModules.registry().descriptors.map(\.id) == [ModuleID("dev.fixture")])
    }

    /// The fixture keeps nothing outside its folder; only the UI-test seam gives it a cleanup (ISA-68).
    @Test func theFixtureHasNoExternalCleanupUnlessATestGivesItOne() {
        #expect(AppModules.entries().allSatisfy { $0.cleanupExternalData == nil })
        var options = AppModules.Options()
        options.fixtureCleanup = { _ in }
        #expect(AppModules.entries(options).first?.cleanupExternalData != nil)
    }
}
