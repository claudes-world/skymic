// swift-tools-version: 6.0
// SPDX-License-Identifier: MIT
import PackageDescription

let package = Package(
    name: "defaults-watch",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "defaults-watch", targets: ["defaults-watch"]),
    ],
    targets: [
        .target(
            name: "DefaultsWatchCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
            ]
        ),
        .executableTarget(
            name: "defaults-watch",
            dependencies: ["DefaultsWatchCore"],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
            ]
        ),
        .testTarget(
            name: "DefaultsWatchTests",
            dependencies: ["DefaultsWatchCore"]
        ),
    ]
)
