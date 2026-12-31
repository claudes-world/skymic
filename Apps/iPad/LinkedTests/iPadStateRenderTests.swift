// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import SwiftUI
import UIKit
import XCTest
@testable import MicLinkPreview

@MainActor
final class iPadStateRenderTests: XCTestCase {
    private struct ViewportSpec {
        let size: CGSize
        let horizontalSizeClass: UIUserInterfaceSizeClass
        let verticalSizeClass: UIUserInterfaceSizeClass
        let interfaceStyle: UIUserInterfaceStyle
        let contentSizeCategory: UIContentSizeCategory

        init(
            width: CGFloat,
            height: CGFloat,
            horizontal: UIUserInterfaceSizeClass,
            vertical: UIUserInterfaceSizeClass = .regular,
            style: UIUserInterfaceStyle = .light,
            contentSize: UIContentSizeCategory = .large
        ) {
            self.size = CGSize(width: width, height: height)
            self.horizontalSizeClass = horizontal
            self.verticalSizeClass = vertical
            self.interfaceStyle = style
            self.contentSizeCategory = contentSize
        }

        static let ipadDefault = ViewportSpec(width: 540, height: 1080, horizontal: .regular)
        static let ipadPairingSheet = ViewportSpec(width: 540, height: 740, horizontal: .regular)
        static let ipadFullPortrait = ViewportSpec(width: 834, height: 1194, horizontal: .regular, vertical: .regular)
        static let ipadFullLandscape = ViewportSpec(width: 1194, height: 834, horizontal: .regular, vertical: .regular)
        static let ipadSplitHalfLandscape = ViewportSpec(width: 592, height: 834, horizontal: .regular, vertical: .regular)
        static let ipadSplitThirdPortrait = ViewportSpec(width: 375, height: 1194, horizontal: .compact, vertical: .regular)
        static let ipadSlideOverPortrait = ViewportSpec(width: 320, height: 1194, horizontal: .compact, vertical: .regular)
        static let ipadSlideOverLandscape = ViewportSpec(width: 320, height: 834, horizontal: .compact, vertical: .regular)
        static let ipadDark = ViewportSpec(width: 540, height: 1080, horizontal: .regular, style: .dark)
        static let ipadPairingDark = ViewportSpec(width: 540, height: 740, horizontal: .regular, style: .dark)
        static let ipadLargeText = ViewportSpec(
            width: 540,
            height: 1194,
            horizontal: .regular,
            contentSize: .accessibilityExtraLarge
        )
        static let ipadLargeTextSlideOver = ViewportSpec(
            width: 320,
            height: 1194,
            horizontal: .compact,
            contentSize: .accessibilityExtraLarge
        )
        static let iphonePortrait = ViewportSpec(width: 393, height: 852, horizontal: .compact, vertical: .regular)
        static let iphoneLandscape = ViewportSpec(width: 852, height: 393, horizontal: .compact, vertical: .compact)
    }

    func testRenderAllSenderPairingAndLayoutStatesToPNG() throws {
        let outputDir: URL
        let keepOutput: Bool
        if let configured = ProcessInfo.processInfo.environment["MICLINK_IPAD_RENDER_DIR"],
           !configured.isEmpty {
            outputDir = URL(fileURLWithPath: configured, isDirectory: true)
            keepOutput = true
        } else {
            outputDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("miclink-ipad-states-\(UUID().uuidString)", isDirectory: true)
            keepOutput = false
        }

        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer {
            if !keepOutput {
                try? FileManager.default.removeItem(at: outputDir)
            }
        }

        let hostContainer = try prepareHostContainer()
        var renderedCount = 0

        // 01..40: All main-screen sender, capture, recovery, halt, and notice states
        for entry in SenderStateCatalog.allSenderStates {
            try renderView(
                LinkedSenderView(model: entry.model),
                spec: .ipadDefault,
                in: hostContainer,
                to: outputDir.appendingPathComponent("\(entry.slug).png")
            )
            renderedCount += 1
        }

        // 41..52: All pairing flow steps and six required results
        for entry in SenderStateCatalog.allPairingStates {
            try renderView(
                PairingView(model: entry.model),
                spec: .ipadPairingSheet,
                in: hostContainer,
                to: outputDir.appendingPathComponent("\(entry.slug).png")
            )
            renderedCount += 1
        }

        // 53..65: Form factors (Split View, Slide Over, orientations, dark mode, large text, iPhone
        let layoutCaptures: [(String, AnyView, ViewportSpec)] = [
            ("53-layout-ipad-fullscreen-portrait", AnyView(LinkedSenderView(model: SenderStateCatalog.connectedSending)), .ipadFullPortrait),
            ("54-layout-ipad-fullscreen-landscape", AnyView(LinkedSenderView(model: SenderStateCatalog.connectedSending)), .ipadFullLandscape),
            ("55-layout-ipad-splitview-half-landscape", AnyView(LinkedSenderView(model: SenderStateCatalog.connectedSending)), .ipadSplitHalfLandscape),
            ("56-layout-ipad-splitview-third-portrait", AnyView(LinkedSenderView(model: SenderStateCatalog.recoveryAudioStalled)), .ipadSplitThirdPortrait),
            ("57-layout-ipad-slideover-portrait", AnyView(LinkedSenderView(model: SenderStateCatalog.connectedSending)), .ipadSlideOverPortrait),
            ("58-layout-ipad-slideover-landscape", AnyView(LinkedSenderView(model: SenderStateCatalog.connectedMuted)), .ipadSlideOverLandscape),
            ("59-layout-ipad-dark-mode", AnyView(LinkedSenderView(model: SenderStateCatalog.connectedSending)), .ipadDark),
            ("60-layout-ipad-pairing-dark-mode", AnyView(PairingView(model: SenderStateCatalog.pairingConfirmReplacingDefaultPort)), .ipadPairingDark),
            ("61-layout-ipad-large-text", AnyView(LinkedSenderView(model: SenderStateCatalog.connectedSending)), .ipadLargeText),
            ("62-layout-ipad-large-text-slideover", AnyView(LinkedSenderView(model: SenderStateCatalog.recoveryAudioStalled)), .ipadLargeTextSlideOver),
            ("63-layout-iphone-portrait", AnyView(LinkedSenderView(model: SenderStateCatalog.connectedSending)), .iphonePortrait),
            ("64-layout-iphone-landscape", AnyView(LinkedSenderView(model: SenderStateCatalog.connectedSending)), .iphoneLandscape),
            ("65-layout-iphone-pairing", AnyView(PairingView(model: SenderStateCatalog.pairingEntryFilled)), .iphonePortrait),
        ]

        for (slug, view, spec) in layoutCaptures {
            try renderView(
                view,
                spec: spec,
                in: hostContainer,
                to: outputDir.appendingPathComponent("\(slug).png")
            )
            renderedCount += 1
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: outputDir.path)
            .filter { $0.hasSuffix(".png") }
            .sorted()
        XCTAssertEqual(files.count, renderedCount)
        XCTAssertEqual(renderedCount, 68)
    }

    func testRenderPausedAndMutedAppSnapshot() throws {
        let outputDir: URL
        let keepOutput: Bool
        if let configured = ProcessInfo.processInfo.environment["SKYMIC_R04C_SHOTS_DIR"],
           !configured.isEmpty
        {
            outputDir = URL(fileURLWithPath: configured, isDirectory: true)
            keepOutput = true
        } else {
            outputDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skymic-r04c-ipad-\(UUID().uuidString)", isDirectory: true)
            keepOutput = false
        }
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer {
            if !keepOutput {
                try? FileManager.default.removeItem(at: outputDir)
            }
        }

        let pausedMutedModel = iPadSenderModel(
            pairedMac: SenderStateCatalog.pairedMac,
            wanted: true,
            muted: true,
            everConnected: true,
            capture: .interrupted(""),
            connectionPhase: .connected,
            activeLink: ActiveLinkSnapshot(
                committed: true,
                iceConnected: true,
                dtlsConnected: true,
                boundaryMatches: true,
                selectedByMac: true,
                macOutputAvailable: true,
                healthy: true,
                hasHealthReport: true,
                lastAudioReportAgeMs: nil
            ),
            networkQuality: SenderStateCatalog.goodNetwork
        )
        XCTAssertFalse(pausedMutedModel.canToggleMuteInApp)
        XCTAssertEqual(pausedMutedModel.unmuteDisabledReason, "Microphone is paused")

        let hostContainer = try prepareHostContainer()
        try renderView(
            LinkedSenderView(model: pausedMutedModel),
            spec: .ipadDefault,
            in: hostContainer,
            to: outputDir.appendingPathComponent("ipad-app-paused-muted.png")
        )
        try renderView(
            LinkedSenderView(model: pausedMutedModel),
            spec: .iphonePortrait,
            in: hostContainer,
            to: outputDir.appendingPathComponent("iphone-app-paused-muted.png")
        )
    }

    private func prepareHostContainer() throws -> UIViewController {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "No active UIWindowScene available in simulator test host"
        )
        let window = try XCTUnwrap(
            scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first,
            "No UIWindow available in simulator test host"
        )
        let container = UIViewController()
        container.view.backgroundColor = .systemBackground
        container.view.clipsToBounds = false
        window.rootViewController = container
        window.makeKeyAndVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return container
    }

    private func renderView<V: View>(
        _ view: V,
        spec: ViewportSpec,
        in container: UIViewController,
        to url: URL
    ) throws {
        let hosting = UIHostingController(rootView: view)
        hosting.overrideUserInterfaceStyle = spec.interfaceStyle
        hosting.traitOverrides.horizontalSizeClass = spec.horizontalSizeClass
        hosting.traitOverrides.verticalSizeClass = spec.verticalSizeClass
        hosting.traitOverrides.userInterfaceStyle = spec.interfaceStyle
        hosting.traitOverrides.preferredContentSizeCategory = spec.contentSizeCategory

        container.addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = true
        hosting.view.autoresizingMask = []
        hosting.view.frame = CGRect(origin: .zero, size: spec.size)
        hosting.view.backgroundColor = .systemGroupedBackground
        container.view.addSubview(hosting.view)
        hosting.didMove(toParent: container)

        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        hosting.view.layoutIfNeeded()

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: spec.size, format: format)
        let renderDeadline = Date().addingTimeInterval(5.0)
        var image = renderer.image { _ in
            hosting.view.drawHierarchy(in: CGRect(origin: .zero, size: spec.size), afterScreenUpdates: true)
        }
        var pngData = try XCTUnwrap(image.pngData(), "Failed to encode PNG for \(url.lastPathComponent)")
        while pngData.count <= 4_000 && Date() < renderDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hosting.view.layoutIfNeeded()
            image = renderer.image { _ in
                hosting.view.drawHierarchy(in: CGRect(origin: .zero, size: spec.size), afterScreenUpdates: true)
            }
            pngData = try XCTUnwrap(image.pngData(), "Failed to encode PNG for \(url.lastPathComponent)")
        }

        hosting.willMove(toParent: nil)
        hosting.view.removeFromSuperview()
        hosting.removeFromParent()

        XCTAssertGreaterThan(pngData.count, 4_000, "PNG unexpectedly small for \(url.lastPathComponent)")
        XCTAssertEqual(Int(image.size.width * image.scale), Int(spec.size.width * 2.0))
        XCTAssertEqual(Int(image.size.height * image.scale), Int(spec.size.height * 2.0))
        try pngData.write(to: url, options: .atomic)
    }
}
