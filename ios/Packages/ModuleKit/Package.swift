// swift-tools-version: 6.2
import PackageDescription

// ModuleKit is the public module API. A module target depends on ModuleKit and may add a third-party library this manifest
// declares (GRDB, SwiftTerm). It never depends on ModuleHost, the app, or another module, so a module can't import the app
// target, shell tables, auth tokens, or another module. The one exception is another module's `<Name>Contracts` target,
// which holds only the capability types that module provides (NotesContracts, BrowserContracts) and depends on ModuleKit
// alone. This is a compile-time boundary, not a sandbox. ModuleHost is the shell-side startup runner and is imported only
// by the app.
let package = Package(
    name: "ModuleKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "ModuleKit", targets: ["ModuleKit"]),
        .library(name: "ModuleHost", targets: ["ModuleHost"]),
        .library(name: "FixtureModule", targets: ["FixtureModule"]),
        .library(name: "TemplateModule", targets: ["TemplateModule"]),
        .library(name: "NotesModule", targets: ["NotesModule"]),
        .library(name: "BrowserModule", targets: ["BrowserModule"]),
        .library(name: "TerminalModule", targets: ["TerminalModule"]),
    ],
    dependencies: [
        // Pinned exactly like the app's (project.pbxproj), so `swift test` here builds the GRDB the app ships, and the
        // app builds one copy for both. Change the two together.
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.11.1"),
        // The terminal emulator, for the Terminal alone. Pinned exactly like the app's too, for the same reason.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.6"),
    ],
    targets: [
        .target(name: "ModuleKit"),
        .target(name: "ModuleHost", dependencies: ["ModuleKit"]),
        // Calls Notes' CreateNote ("Save to Notes") and the Browser's OpenURL ("Open in Browser") through their contracts,
        // never NotesModule or BrowserModule themselves.
        .target(name: "FixtureModule", dependencies: ["ModuleKit", "NotesContracts", "BrowserContracts"]),
        // The smallest correct module, to copy when starting a new one (see AUTHORING.md). The app doesn't register it.
        .target(name: "TemplateModule", dependencies: ["ModuleKit"]),
        // The capabilities Notes provides (CreateNote). Callers (the Fixture, later the Browser) depend on this alone.
        .target(name: "NotesContracts", dependencies: ["ModuleKit"]),
        // The capabilities the Browser provides (OpenURL, and the agent's tab and page actions). Callers (the Fixture, the
        // Terminal's agent bridge, later Tasks) depend on this alone.
        .target(name: "BrowserContracts", dependencies: ["ModuleKit"]),
        // The first product module: plain-text notes in one SQLite file under its storage root.
        .target(name: "NotesModule", dependencies: ["ModuleKit", "NotesContracts", .product(name: "GRDB", package: "GRDB.swift")]),
        // The web browser: tabs on a WebKit data store of its own for each account (ISA-74), saved in one SQLite file under
        // its storage root (ISA-75). The store lives with WebKit, so it has an external cleanup.
        .target(name: "BrowserModule", dependencies: ["ModuleKit", "BrowserContracts", .product(name: "GRDB", package: "GRDB.swift")]),
        // A remote shell over a WebSocket, and the bridge that lets the agent in it call other modules' capabilities by ID.
        // It depends on no contracts: it passes JSON through and never knows a capability's types.
        .target(name: "TerminalModule", dependencies: ["ModuleKit", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .testTarget(name: "ModuleKitTests", dependencies: ["ModuleKit", "ModuleHost", "FixtureModule", "NotesContracts", "BrowserContracts"]),
        .testTarget(name: "TemplateModuleTests", dependencies: ["ModuleKit", "ModuleHost", "TemplateModule"]),
        // Only the contract, so these tests prove a caller needs nothing else.
        .testTarget(name: "NotesContractsTests", dependencies: ["ModuleKit", "NotesContracts"]),
        .testTarget(name: "BrowserContractsTests", dependencies: ["ModuleKit", "BrowserContracts"]),
        // Pages and the store directory are behind fakes here, and saved stores run in the app's tests. Two exceptions: the
        // agent's page scripts run in a real web view on local HTML (`BrowserPageScriptTests`), and the cold-start exit
        // tests call WebKit's static store calls in a child process.
        .testTarget(name: "BrowserModuleTests", dependencies: ["ModuleKit", "ModuleHost", "BrowserModule", "BrowserContracts", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "NotesModuleTests", dependencies: ["ModuleKit", "ModuleHost", "NotesModule", "NotesContracts", .product(name: "GRDB", package: "GRDB.swift")]),
        // The real WebSocket runs here, against a server on 127.0.0.1. The emulator view is behind a fake, and the Keychain
        // runs in the app's tests.
        .testTarget(name: "TerminalModuleTests", dependencies: ["ModuleKit", "ModuleHost", "TerminalModule"]),
    ]
)
