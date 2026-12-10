// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeskVeil",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "DeskVeilCore", targets: ["DeskVeilCore"]),
        .executable(name: "DeskVeil", targets: ["DeskVeil"]),
        .executable(name: "deskveil-mcp", targets: ["DeskVeilMCP"])
    ],
    targets: [
        .target(
            name: "DeskVeilCore",
            path: "Sources/DeskVeilCore"
        ),
        .executableTarget(
            name: "DeskVeil",
            dependencies: ["DeskVeilCore"],
            path: "Sources/DeskVeil",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("IOKit"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("Carbon"),
                .linkedFramework("Network"),
                .linkedFramework("ServiceManagement"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "DeskVeilMCP",
            dependencies: ["DeskVeilCore"],
            path: "Sources/DeskVeilMCP"
        ),
        .executableTarget(
            name: "DeskVeilSelfTest",
            dependencies: ["DeskVeilCore"],
            path: "Tests/DeskVeilCoreTests"
        )
    ]
)
