// swift-tools-version: 6.0
// SPDX-License-Identifier: MIT
import PackageDescription

let package = Package(
    name: "MicOutput",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "MicOutput",
            targets: ["MicOutput"]
        ),
    ],
    dependencies: [
        .package(path: "../MicLinkCore"),
    ],
    targets: [
        .target(
            name: "CMicOutputRT",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
            ]
        ),
        .target(
            name: "MicOutput",
            dependencies: [
                "CMicOutputRT",
                .product(name: "MicLinkCore", package: "MicLinkCore"),
            ],
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
            ]
        ),
        .testTarget(
            name: "MicOutputTests",
            dependencies: [
                "MicOutput",
                "CMicOutputRT",
                .product(name: "MicLinkCore", package: "MicLinkCore"),
            ]
        ),
    ]
)
