// swift-tools-version: 6.0
// Every target is declared here once; later work adds sources, never targets.
// Boundaries (see the architecture contract): SeatCore depends on nothing,
// SeatEngine imports no driver, drivers never import each other, and only
// PolypointerApp, ProbeDriver and CompatSuite link concrete drivers.

import PackageDescription

let drivers: [Target.Dependency] = [
    "AXDriver", "CaptureDriver", "CDPDriver", "EventDriver", "HIDPointers",
]
let nonDriverLibraries: [Target.Dependency] = [
    "SeatCore", "SeatEngine", "SystemKit", "GuardKit", "OverlayUI", "MCPHost",
]

// The random lists of AXDriverTests run mostly in these two targets and need four times the CPU time when
// nothing is optimised. Only debug builds change. -assert-config Debug keeps the assertions, and
// RuntimeChecksTests prove for both targets that the checks still stop a wrong program.
let optimizedInDebug: [SwiftSetting] = [.unsafeFlags(["-O", "-assert-config", "Debug"], .when(configuration: .debug))]

let libraries: [Target] = [
    .target(name: "SeatCore", swiftSettings: optimizedInDebug),
    .target(
        name: "SeatEngine",
        dependencies: ["SeatCore"],
        resources: [.copy("Resources/lease-deny-list.json")]
    ),
    .target(
        name: "SystemKit",
        dependencies: ["SeatCore"],
        resources: [.copy("Resources/capabilities.json")]
    ),
    .target(
        name: "MCPHost",
        dependencies: [
            "SeatCore", "SeatEngine", "SystemKit",
            .product(name: "MCP", package: "swift-sdk"),
        ]
    ),
    .target(
        name: "OverlayUI",
        dependencies: ["SeatCore", "SeatEngine"],
        resources: [.process("Resources")]
    ),
    .target(name: "GuardKit", dependencies: ["SeatCore", "SystemKit"]),
    .target(name: "AXDriver", dependencies: ["SeatCore", "SystemKit"], swiftSettings: optimizedInDebug),
    .target(name: "CaptureDriver", dependencies: ["SeatCore", "SystemKit"]),
    .target(name: "CDPDriver", dependencies: ["SeatCore", "SystemKit"]),
    .target(name: "EventDriver", dependencies: ["SeatCore", "SystemKit", "GuardKit"]),
    .target(name: "HIDPointers", dependencies: ["SeatCore", "SystemKit"]),
]

let executables: [Target] = [
    .executableTarget(name: "PolypointerApp", dependencies: nonDriverLibraries + drivers),
    .executableTarget(name: "SeatRelay", dependencies: ["SeatCore"]),
    .executableTarget(name: "FocusWatchdog", dependencies: ["GuardKit"]),
    .executableTarget(name: "ProbeTarget"),
    .executableTarget(name: "ProbeDriver", dependencies: nonDriverLibraries + drivers),
    .executableTarget(name: "CompatSuite", dependencies: nonDriverLibraries + drivers),
]

// With Command Line Tools and the default swiftbuild system, test compiles intermittently
// fail with "plugin for module 'TestingMacros' not found" because the scanner is not always
// given the Swift Testing plugin directory. Naming it explicitly makes `swift test` reliable.
// The path is a search location, not a requirement: it is searched wherever Command Line Tools
// are installed, including when Xcode's toolchain is the one compiling, so a large version gap
// between the two can make the plugin there too old. Where that happens, update Command Line
// Tools or remove this flag. `unsafeFlags` also stops other packages from depending on this one.
let cltTestingPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"

let tests: [Target] = libraries.map { library in
    .testTarget(
        name: "\(library.name)Tests",
        dependencies: [.target(name: library.name)],
        swiftSettings: [.unsafeFlags(["-plugin-path", cltTestingPlugins])]
    )
} + [
    .testTarget(
        name: "PolypointerAppTests",
        dependencies: ["PolypointerApp"],
        swiftSettings: [.unsafeFlags(["-plugin-path", cltTestingPlugins])]
    ),
]

let package = Package(
    name: "Polypointer",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "PolypointerApp", targets: ["PolypointerApp"]),
        .executable(name: "SeatRelay", targets: ["SeatRelay"]),
        .executable(name: "FocusWatchdog", targets: ["FocusWatchdog"]),
        .executable(name: "ProbeTarget", targets: ["ProbeTarget"]),
        .executable(name: "ProbeDriver", targets: ["ProbeDriver"]),
        .executable(name: "CompatSuite", targets: ["CompatSuite"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0"),
    ],
    targets: libraries + executables + tests,
    swiftLanguageModes: [.v6]
)

// The driver starts one compiler process for each file of a small target, and each of them repeats what all of them
// need. With two for each target a clean build takes a fifth less CPU time, but an edit after which a whole target
// compiles again up to a second more. AXDriver and its tests keep one for each file, because they end the longest
// chain of the build.
for target in package.targets where !["AXDriver", "AXDriverTests"].contains(target.name) {
    target.swiftSettings = (target.swiftSettings ?? []) + [.unsafeFlags(["-driver-batch-count", "2"], .when(configuration: .debug))]
}
