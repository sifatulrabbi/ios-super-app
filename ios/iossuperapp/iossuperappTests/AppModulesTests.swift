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
    @Test func everyBuildShipsNotes() {
        #expect(AppModules.shippedEntries().map(\.descriptor.id) == [ModuleID("core.notes")])
        #expect(AppModules.entries().prefix(1).map(\.descriptor.id) == [ModuleID("core.notes")], "entries() starts with what ships")
    }

    /// In display-name order, the order the registry sorts into. This test runs in Debug, where the fixture is added.
    @Test func debugBuildsIncludeTheFixtureAndNotes() {
        #expect(AppModules.registry().descriptors.map(\.id) == [ModuleID("dev.fixture"), ModuleID("core.notes")])
    }

    /// Neither module keeps anything outside its folder; only the UI-test seam gives the fixture a cleanup (ISA-68).
    @Test func noModuleHasAnExternalCleanupUnlessATestGivesTheFixtureOne() {
        #expect(AppModules.entries().allSatisfy { $0.cleanupExternalData == nil })
        var options = AppModules.Options()
        options.fixtureCleanup = { _ in }
        let entries = AppModules.entries(options)
        #expect(entries.first { $0.descriptor.id == ModuleID("dev.fixture") }?.cleanupExternalData != nil)
        #expect(entries.first { $0.descriptor.id == ModuleID("core.notes") }?.cleanupExternalData == nil)
    }
}
