// swift-tools-version: 6.0
import PackageDescription

// Vane is split into modules so a release build never has to optimize the whole app in one
// compiler process (it needed 10.8 GB, more than a CI runner has). Layers, lowest first;
// a module may only use the ones below it. See docs/agents/modules.md.
//   VaneCore   no UI, also compiled into the iOS app (iOS/project.yml)
//   vane       the app: composition root, browser engine, windows (executable)
//
// Release builds share function bodies across modules (-cross-module-optimization), so a
// call into another module is inlined and specialized exactly as it was within one module.
let library: [SwiftSetting] = [.unsafeFlags(["-cross-module-optimization"], .when(configuration: .release))]

let package = Package(
    name: "Vane",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "vane",
            dependencies: ["ExtensionResourceBridge", "VaneCore"],
            path: "Sources/Vane",
            resources: [.copy("EaselFonts"), .copy("WelcomeAssets"), .copy("SpaceEmoji"), .copy("MaxAssets")],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z"),
            ]
        ),
        .target(name: "VaneCore", swiftSettings: library),
        .target(name: "ExtensionResourceBridge", path: "Sources/ExtensionResourceBridge",
                publicHeadersPath: "include", linkerSettings: [.linkedFramework("WebKit")]),
        // Only the XCTest bundle links this early, process-local AppKit setup.
        .target(
            name: "NativeTestHostBootstrap",
            path: "Tests/NativeTestHostBootstrap",
            publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        .testTarget(name: "VaneTests", dependencies: ["vane", "VaneCore", "NativeTestHostBootstrap"])
    ]
)
