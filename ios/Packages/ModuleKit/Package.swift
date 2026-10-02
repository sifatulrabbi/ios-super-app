// swift-tools-version: 6.2
import PackageDescription

// ModuleKit is the public module API. Every module target (FixtureModule, TemplateModule, and any new one) may import only
// ModuleKit, so a module can't import the app target, shell tables, auth tokens, or another module. This is a compile-time
// boundary, not a sandbox. ModuleHost is the shell-side startup runner and is imported only by the app.
let package = Package(
    name: "ModuleKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "ModuleKit", targets: ["ModuleKit"]),
        .library(name: "ModuleHost", targets: ["ModuleHost"]),
        .library(name: "FixtureModule", targets: ["FixtureModule"]),
        .library(name: "TemplateModule", targets: ["TemplateModule"]),
    ],
    targets: [
        .target(name: "ModuleKit"),
        .target(name: "ModuleHost", dependencies: ["ModuleKit"]),
        .target(name: "FixtureModule", dependencies: ["ModuleKit"]),
        // The smallest correct module, to copy when starting a new one (see AUTHORING.md). The app doesn't register it.
        .target(name: "TemplateModule", dependencies: ["ModuleKit"]),
        .testTarget(name: "ModuleKitTests", dependencies: ["ModuleKit", "ModuleHost", "FixtureModule"]),
        .testTarget(name: "TemplateModuleTests", dependencies: ["ModuleKit", "ModuleHost", "TemplateModule"]),
    ]
)
