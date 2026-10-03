// swift-tools-version: 6.2
import PackageDescription

// ModuleKit is the public module API. A module target depends on ModuleKit and may add a third-party library this manifest
// declares (GRDB today). It never depends on ModuleHost, the app, or another module, so a module can't import the app
// target, shell tables, auth tokens, or another module. The one exception is another module's `<Name>Contracts` target,
// which holds only the capability types that module provides (NotesContracts) and depends on ModuleKit alone. This is a
// compile-time boundary, not a sandbox. ModuleHost is the shell-side startup runner and is imported only by the app.
let package = Package(
    name: "ModuleKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "ModuleKit", targets: ["ModuleKit"]),
        .library(name: "ModuleHost", targets: ["ModuleHost"]),
        .library(name: "FixtureModule", targets: ["FixtureModule"]),
        .library(name: "TemplateModule", targets: ["TemplateModule"]),
        .library(name: "NotesModule", targets: ["NotesModule"]),
    ],
    dependencies: [
        // Pinned exactly like the app's (project.pbxproj), so `swift test` here builds the GRDB the app ships, and the
        // app builds one copy for both. Change the two together.
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.11.1"),
    ],
    targets: [
        .target(name: "ModuleKit"),
        .target(name: "ModuleHost", dependencies: ["ModuleKit"]),
        // Calls Notes' CreateNote ("Save to Notes") through its contract, never NotesModule itself.
        .target(name: "FixtureModule", dependencies: ["ModuleKit", "NotesContracts"]),
        // The smallest correct module, to copy when starting a new one (see AUTHORING.md). The app doesn't register it.
        .target(name: "TemplateModule", dependencies: ["ModuleKit"]),
        // The capabilities Notes provides (CreateNote). Callers (the Fixture, later the Browser) depend on this alone.
        .target(name: "NotesContracts", dependencies: ["ModuleKit"]),
        // The first product module: plain-text notes in one SQLite file under its storage root.
        .target(name: "NotesModule", dependencies: ["ModuleKit", "NotesContracts", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "ModuleKitTests", dependencies: ["ModuleKit", "ModuleHost", "FixtureModule", "NotesContracts"]),
        .testTarget(name: "TemplateModuleTests", dependencies: ["ModuleKit", "ModuleHost", "TemplateModule"]),
        // Only the contract, so these tests prove a caller needs nothing else.
        .testTarget(name: "NotesContractsTests", dependencies: ["ModuleKit", "NotesContracts"]),
        .testTarget(name: "NotesModuleTests", dependencies: ["ModuleKit", "ModuleHost", "NotesModule", "NotesContracts", .product(name: "GRDB", package: "GRDB.swift")]),
    ]
)
