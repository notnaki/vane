// swift-tools-version: 6.0
import PackageDescription

// Vane is split into modules so a release build never has to optimize the whole app in one
// compiler process (it needed 10.9 GB, more than a CI runner has). Layers, lowest first;
// a module may only use the ones below it. See docs/agents/modules.md.
//   VaneCore        no UI, also compiled into the iOS app (iOS/project.yml)
//   vane            the browser: engine, tabs, sidebar, windows, design; all per-frame code
//   Vane<Feature>   cold-path features (settings, imports, updater, sync…), above vane
//   VaneApp         the executable: launch sequence, connects features to vane
//
// Never give `vane` -cross-module-optimization: it changes how the optimizer treats code
// inside the module (1,297 per-frame functions compiled differently when it was on).
let library: [SwiftSetting] = [.unsafeFlags(["-cross-module-optimization"], .when(configuration: .release))]

let package = Package(
    name: "Vane",
    platforms: [.macOS("26.0")],
    // `vane-cli` ships as Vane.app/Contents/Helpers/vane (make-app.sh); see docs/CLI.md.
    products: [.executable(name: "vane", targets: ["VaneApp"]), .executable(name: "vane-cli", targets: ["VaneCLI"])],
    targets: [
        // The binary keeps the name `vane`; its target is only main.swift.
        .executableTarget(name: "VaneApp", dependencies: ["vane", "VaneCore", "VaneAI", "VaneChecks", "VaneDevices", "VaneEasel", "VaneImport", "VanePasswords", "VaneSync", "VaneUpdater", "VaneExtensions", "VaneSettings", "VaneLiveFolders", "VaneWindows", "VaneTools", "VaneReader", "VaneBlocker", "VaneLockedFolders", "VaneTranslation", "VaneDownloads", "VaneProfiles", "VaneMenu", "VaneSpaceTools", "VaneCommands", "VaneLibrary", "VaneMedia", "VaneLinks", "VaneSettingsKit", "VaneControl"], path: "Sources/VaneApp"),
        // The shell client: Foundation only, no `vane` import, so it starts instantly.
        .executableTarget(name: "VaneCLI", path: "Sources/VaneCLI"),
        .target(
            name: "vane",
            dependencies: ["ExtensionResourceBridge", "VaneCore"],
            path: "Sources/Vane",
            resources: [.copy("EaselFonts"), .copy("WelcomeAssets"), .copy("SpaceEmoji"), .copy("MaxAssets"), .copy("AIAssets")],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z"),
            ]
        ),
        .target(name: "VaneCore", swiftSettings: library),
        .target(name: "VaneSettingsKit", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneCommands", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneSettings", dependencies: ["vane", "VaneCore", "VaneTools", "VaneUpdater", "VaneBlocker", "VaneCommands", "VaneLinks", "VaneSettingsKit", "VaneReader"]),
        .target(name: "VaneControl", dependencies: ["vane", "VaneCore", "VaneTools", "VaneLiveFolders"]),
        .target(name: "VaneLibrary", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneDownloads", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneProfiles", dependencies: ["vane", "VaneCore", "VanePasswords"]),
        .target(name: "VaneMenu", dependencies: ["vane", "VaneCore", "VaneMedia", "VaneLinks"]),
        .target(name: "VaneMedia", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneLinks", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneSpaceTools", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneReader", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneBlocker", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneLockedFolders", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneTranslation", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneLiveFolders", dependencies: ["vane", "VaneCore", "VanePasswords", "VaneSettingsKit"]),
        .target(name: "VaneWindows", dependencies: ["vane", "VaneCore", "VaneSpaceTools", "VaneLinks", "VaneSettingsKit"]),
        .target(name: "VaneExtensions", dependencies: ["vane", "VaneCore", "ExtensionResourceBridge", "VaneUpdater", "VaneSettingsKit"]),
        .target(name: "VaneAI", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneChecks", dependencies: ["vane", "VaneCore", "VaneControl", "VaneAI", "VaneDevices", "VaneEasel", "VaneImport", "VaneLiveFolders", "VanePasswords", "VaneSync", "VaneUpdater", "VaneTools", "VaneExtensions", "VaneBlocker", "VaneCommands", "VaneLinks", "VaneDownloads", "VaneReader"]),
        .target(name: "VaneTools", dependencies: ["vane", "VaneCore", "VanePasswords", "VaneSettingsKit"]),
        .target(name: "VaneDevices", dependencies: ["vane", "VaneCore"]),
        .target(name: "VaneEasel", dependencies: ["vane", "VaneCore", "VaneDownloads"]),
        .target(name: "VaneImport", dependencies: ["vane", "VaneCore", "VanePasswords", "VaneTools"]),
        .target(name: "VanePasswords", dependencies: ["vane", "VaneCore", "VaneSettingsKit"]),
        .target(name: "VaneSync", dependencies: ["vane", "VaneCore", "VaneAI", "VanePasswords", "VaneExtensions", "VaneBlocker", "VaneSpaceTools", "VaneSettingsKit"]),
        .target(name: "VaneUpdater", dependencies: ["vane", "VaneCore"]),
        .target(name: "ExtensionResourceBridge", path: "Sources/ExtensionResourceBridge",
                publicHeadersPath: "include", linkerSettings: [.linkedFramework("WebKit")]),
        // Only the XCTest bundle links this early, process-local AppKit setup.
        .target(
            name: "NativeTestHostBootstrap",
            path: "Tests/NativeTestHostBootstrap",
            publicHeadersPath: "include",
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        .testTarget(name: "VaneTests", dependencies: ["VaneApp", "vane", "VaneCore", "VaneAI", "VaneChecks", "VaneDevices", "VaneEasel", "VaneImport", "VanePasswords", "VaneSync", "VaneUpdater", "VaneExtensions", "VaneSettings", "VaneLiveFolders", "VaneWindows", "VaneTools", "VaneReader", "VaneBlocker", "VaneLockedFolders", "VaneTranslation", "VaneDownloads", "VaneProfiles", "VaneMenu", "VaneSpaceTools", "VaneCommands", "VaneLibrary", "VaneMedia", "VaneLinks", "VaneSettingsKit", "VaneControl", "VaneCLI", "NativeTestHostBootstrap"])
    ]
)
