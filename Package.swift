// swift-tools-version: 6.2

import PackageDescription

// SwiftPM covers the platform-independent core so `swift test` runs fast.
// SkilliStores links to the app's own stores that need nothing else of it
// (Sources/Skilli), so its tests can make their writes fail; the app does not
// use it. The app itself is built from `project.yml` (XcodeGen → Skilli.xcodeproj).
let package = Package(
    name: "Skilli",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "SkilliCore", targets: ["SkilliCore"])
    ],
    targets: [
        .target(
            name: "SkilliCore",
            path: "Sources/SkilliCore"
        ),
        .testTarget(
            name: "SkilliCoreTests",
            dependencies: ["SkilliCore", "SkilliStores"],
            path: "Tests/SkilliCoreTests"
        ),
        .target(
            name: "SkilliStores",
            dependencies: ["SkilliCore"],
            path: "Sources/SkilliStores"
        ),
        .testTarget(
            name: "SkilliStoresTests",
            dependencies: ["SkilliCore", "SkilliStores"],
            path: "Tests/SkilliStoresTests"
        )
    ]
)
