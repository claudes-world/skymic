// swift-tools-version: 6.0
// SPDX-License-Identifier: MIT
import PackageDescription

let package = Package(
    name: "tone-out",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "ToneOutCore", targets: ["ToneOutCore"]),
        .executable(name: "tone-out", targets: ["tone-out"]),
        .executable(name: "blackhole-rate", targets: ["blackhole-rate"]),
    ],
    dependencies: [
        .package(path: "../../Packages/MicLinkCore"),
        .package(path: "../../Packages/MicOutput"),
    ],
    targets: [
        .target(
            name: "CToneOutRT",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
            ]
        ),
        .target(
            name: "ToneOutCore",
            dependencies: [
                "CToneOutRT",
                .product(name: "MicLinkCore", package: "MicLinkCore"),
                .product(name: "MicOutput", package: "MicOutput"),
            ],
            linkerSettings: [
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
            ]
        ),
        .executableTarget(
            name: "tone-out",
            dependencies: [
                "ToneOutCore",
                .product(name: "MicLinkCore", package: "MicLinkCore"),
                .product(name: "MicOutput", package: "MicOutput"),
            ],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
            ]
        ),
        .executableTarget(
            name: "blackhole-rate",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
            ]
        ),
        .testTarget(
            name: "ToneOutTests",
            dependencies: [
                "CToneOutRT",
                "ToneOutCore",
                .product(name: "MicLinkCore", package: "MicLinkCore"),
                .product(name: "MicOutput", package: "MicOutput"),
            ]
        ),
    ]
)
