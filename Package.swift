// swift-tools-version: 6.1
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Swooshy",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14),
    ],
    targets: [
        .target(
            name: "CMultitouchShim",
            path: "Sources/CMultitouchShim",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "Swooshy",
            dependencies: ["CMultitouchShim"],
            resources: [
                .process("Resources"),
            ]
        ),
        .testTarget(
            name: "SwooshyTests",
            dependencies: ["Swooshy", "CMultitouchShim"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
