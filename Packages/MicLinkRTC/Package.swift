// swift-tools-version: 6.0
// SPDX-License-Identifier: MIT
import PackageDescription

let package = Package(
    name: "MicLinkRTC",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "MicLinkRTC",
            targets: ["MicLinkRTC"]
        ),
        .library(
            name: "MicLinkSignaling",
            targets: ["MicLinkSignaling"]
        ),
    ],
    dependencies: [
        .package(path: "../MicLinkCore"),
        .package(url: "https://github.com/livekit/webrtc-xcframework.git", exact: "150.7871.10"),
    ],
    targets: [
        .target(
            name: "MicLinkRTC",
            dependencies: [
                .product(name: "MicLinkCore", package: "MicLinkCore"),
                .product(name: "LiveKitWebRTC", package: "webrtc-xcframework"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "MicLinkSignaling",
            dependencies: [
                .product(name: "MicLinkCore", package: "MicLinkCore"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "MicLinkRTCTests",
            dependencies: [
                "MicLinkRTC",
                .product(name: "MicLinkCore", package: "MicLinkCore"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "MicLinkSignalingTests",
            dependencies: [
                "MicLinkSignaling",
                .product(name: "MicLinkCore", package: "MicLinkCore"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
