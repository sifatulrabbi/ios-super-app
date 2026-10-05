import Testing
import ModuleKit
import ModuleHost
@testable import iossuperapp

struct AppModulesTests {
    /// `AppModules.registry()` stops the app on an invalid registry, so this test is what keeps a bad entry from shipping.
    @Test func theCompiledRegistryIsValid() throws {
        _ = try ModuleRegistry(AppModules.entries())
    }

    /// What every build ships, Release included: `shippedEntries()` has no `#if`, so this holds whatever the build's flags.
    /// (`scripts/check-release-config.sh` proves only that the Release build compiles and is configured.)
    @Test func everyBuildShipsTheBrowserAndNotes() {
        let shipped = [ModuleID("core.browser"), ModuleID("core.notes")]
        #expect(AppModules.shippedEntries().map(\.descriptor.id) == shipped)
        #expect(AppModules.entries().prefix(2).map(\.descriptor.id) == shipped, "entries() starts with what ships")
    }

    /// In display-name order, the order the registry sorts into. This test runs in Debug, where the fixture is added.
    @Test func debugBuildsIncludeTheBrowserTheFixtureAndNotes() {
        #expect(AppModules.registry().descriptors.map(\.id) == [ModuleID("core.browser"), ModuleID("dev.fixture"), ModuleID("core.notes")])
    }

    /// Only the Browser keeps something outside its folder (its WebKit store, ISA-74); otherwise only the UI-test seam
    /// gives the fixture a cleanup (ISA-68).
    @Test func onlyTheBrowserHasAnExternalCleanupUnlessATestGivesTheFixtureOne() {
        #expect(AppModules.entries().filter { $0.cleanupExternalData != nil }.map(\.descriptor.id) == [ModuleID("core.browser")])
        var options = AppModules.Options()
        options.fixtureCleanup = { _ in }
        let entries = AppModules.entries(options)
        #expect(entries.first { $0.descriptor.id == ModuleID("dev.fixture") }?.cleanupExternalData != nil)
        #expect(entries.first { $0.descriptor.id == ModuleID("core.notes") }?.cleanupExternalData == nil)
    }
}
