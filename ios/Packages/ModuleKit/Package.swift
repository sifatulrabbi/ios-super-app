// swift-tools-version: 6.2
import PackageDescription

// ModuleKit is the public module API. FixtureModule may import only ModuleKit, so a module cannot reach the app target,
// shell tables, auth tokens, or another module. ModuleHost is the shell-side startup runner and is imported only by the app.
let package = Package(
    name: "ModuleKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "ModuleKit", targets: ["ModuleKit"]),
        .library(name: "ModuleHost", targets: ["ModuleHost"]),
        .library(name: "FixtureModule", targets: ["FixtureModule"]),
    ],
    targets: [
        .target(name: "ModuleKit"),
        .target(name: "ModuleHost", dependencies: ["ModuleKit"]),
        .target(name: "FixtureModule", dependencies: ["ModuleKit"]),
        .testTarget(name: "ModuleKitTests", dependencies: ["ModuleKit", "ModuleHost", "FixtureModule"]),
    ]
)
