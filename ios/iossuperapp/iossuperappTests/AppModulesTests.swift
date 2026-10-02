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
}
