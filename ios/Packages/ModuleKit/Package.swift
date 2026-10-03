// swift-tools-version: 6.2
import PackageDescription

// ModuleKit is the public module API. A module target depends on ModuleKit and may add a third-party library this manifest
// declares (GRDB today). It never depends on ModuleHost, the app, or another module, so a module can't import the app
// target, shell tables, auth tokens, or another module. This is a compile-time boundary, not a sandbox. ModuleHost is the
// shell-side startup runner and is imported only by the app.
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
        .target(name: "FixtureModule", dependencies: ["ModuleKit"]),
        // The smallest correct module, to copy when starting a new one (see AUTHORING.md). The app doesn't register it.
        .target(name: "TemplateModule", dependencies: ["ModuleKit"]),
        // The first product module: plain-text notes in one SQLite file under its storage root.
        .target(name: "NotesModule", dependencies: ["ModuleKit", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "ModuleKitTests", dependencies: ["ModuleKit", "ModuleHost", "FixtureModule"]),
        .testTarget(name: "TemplateModuleTests", dependencies: ["ModuleKit", "ModuleHost", "TemplateModule"]),
        .testTarget(name: "NotesModuleTests", dependencies: ["ModuleKit", "ModuleHost", "NotesModule", .product(name: "GRDB", package: "GRDB.swift")]),
    ]
)
