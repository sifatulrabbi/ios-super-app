import Testing
import ModuleKit
import ModuleHost

struct ModuleIDTests {
    @Test(arguments: ["dev.fixture", "app.notes", "com.example.browser-tabs", "a1.b2"])
    func acceptsLowercaseDottedNames(_ raw: String) {
        #expect(ModuleID(raw).isValid)
    }

    @Test(arguments: ["", "fixture", "Dev.fixture", "dev..fixture", "dev.fixture.", ".dev", "dev/fixture", "../dev.fixture", "1dev.fixture", "dev.-fixture", "dev.fix ture"])
    func rejectsNamesThatCannotBeADirectoryOrKey(_ raw: String) {
        #expect(!ModuleID(raw).isValid)
    }
}

struct ModuleRegistryTests {
    @Test func keepsEntriesSortedByDisplayName() throws {
        let registry = try ModuleRegistry([
            .scripted(id: "dev.zeta", name: "Zeta"),
            .scripted(id: "dev.alpha", name: "alpha"),
            .scripted(id: "dev.mid", name: "Mid"),
        ])
        #expect(registry.descriptors.map(\.displayName) == ["alpha", "Mid", "Zeta"])
    }

    @Test func rejectsDuplicateIDs() {
        #expect(throws: ModuleRegistry.Error.duplicateID(ModuleID("dev.same"))) {
            try ModuleRegistry([.scripted(id: "dev.same", name: "One"), .scripted(id: "dev.same", name: "Two")])
        }
    }

    @Test func rejectsInvalidIDs() {
        #expect(throws: ModuleRegistry.Error.invalidID(ModuleID("Bad"))) {
            try ModuleRegistry([.scripted(id: "Bad", name: "Bad")])
        }
    }

    @Test func rejectsSchemaVersionsBelowOne() {
        #expect(throws: ModuleRegistry.Error.invalidSchemaVersion(ModuleID("dev.zero"))) {
            try ModuleRegistry([.scripted(id: "dev.zero", name: "Zero", storageSchemaVersion: 0)])
        }
    }
}
