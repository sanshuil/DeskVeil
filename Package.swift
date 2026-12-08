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
            name: "CZstd",
            path: "Sources/CZstd",
            publicHeadersPath: "include"
        ),
        .target(
            name: "DeskVeilCore",
            path: "Sources/DeskVeilCore"
        ),
        .executableTarget(
            name: "DeskVeil",
            dependencies: ["DeskVeilCore", "CZstd"],
            path: "Sources/DeskVeil",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("IOKit"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("Carbon"),
                .linkedFramework("Network"),
                .linkedFramework("ServiceManagement")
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
