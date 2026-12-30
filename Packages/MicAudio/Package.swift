// swift-tools-version: 6.0
// SPDX-License-Identifier: MIT
import PackageDescription

let package = Package(
    name: "MicAudio",
    platforms: [
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "MicCapture",
            targets: ["MicCapture"]
        ),
    ],
    dependencies: [
        .package(path: "../MicLinkCore"),
    ],
    targets: [
        .target(
            name: "CMicCaptureRT",
            publicHeadersPath: "include"
        ),
        .target(
            name: "MicCapture",
            dependencies: [
                "CMicCaptureRT",
                .product(name: "MicLinkCore", package: "MicLinkCore"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
        .testTarget(
            name: "MicCaptureTests",
            dependencies: [
                "MicCapture",
                "CMicCaptureRT",
                .product(name: "MicLinkCore", package: "MicLinkCore"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
