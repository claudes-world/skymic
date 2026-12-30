// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import MicLinkCore
import SwiftUI
import XCTest

final class FloatingIslandTests: XCTestCase {

    // MARK: - 1. State Mapping Across Entire ReceiverStateCatalog

    func testIslandModelMapsEveryCatalogStateAccurately() {
        // Hidden when no session or asleep.
        for hiddenModel in [
            ReceiverStateCatalog.startingUp,
            ReceiverStateCatalog.unpaired,
            ReceiverStateCatalog.waitingForDevice,
            ReceiverStateCatalog.tailscaleUnavailable,
            ReceiverStateCatalog.portInUse,
            ReceiverStateCatalog.boundaryViolation,
            ReceiverStateCatalog.asleep,
            ReceiverStateCatalog.microphonePermissionNeeded,
            ReceiverStateCatalog.microphonePermissionDenied,
        ] {
            let island = IslandModel.from(hiddenModel)
            XCTAssertFalse(island.isVisible, "Expected hidden island for \(hiddenModel.connectionStateTitle)")
            XCTAssertFalse(island.showsLiveWaves)
        }

        // Live unmuted receiving -> red dot + waves.
        let live = IslandModel.from(ReceiverStateCatalog.receivingLive)
        XCTAssertTrue(live.isVisible)
        XCTAssertEqual(live.visualState, .live(impaired: false))
        XCTAssertTrue(live.showsLiveWaves)
        XCTAssertNil(live.compactWord)
        XCTAssertEqual(live.deviceName, "iPad Pro")
        XCTAssertEqual(live.statusTitle, ReceiverStateCatalog.receivingLive.connectionStateTitle)
        XCTAssertTrue(live.muteControl.canToggle)
        XCTAssertFalse(live.muteControl.isMuted)

        // Impaired live shows live real waves + Mute unknown!
        let impaired = IslandModel.from(ReceiverStateCatalog.receivingImpairedPath)
        XCTAssertEqual(impaired.visualState, .muteUnknown)
        XCTAssertTrue(impaired.showsLiveWaves)
        XCTAssertEqual(impaired.compactWord, "Mute unknown")
        XCTAssertEqual(impaired.statusBadge, "Mute unknown")
        XCTAssertTrue(impaired.accessibilitySummary.contains("Mute unknown"))
        XCTAssertTrue(impaired.muteControl.buttonTargetMuted, "Mute unknown button must always offer explicit Mute")

        // Mute unknown after unanswered timeout -> Mute unknown in both sizes, menu bar, VoiceOver, with real waves!
        let muteUnknown = IslandModel.from(ReceiverStateCatalog.receivingMuteUnknown)
        XCTAssertEqual(muteUnknown.visualState, .muteUnknown)
        XCTAssertTrue(muteUnknown.showsLiveWaves)
        XCTAssertEqual(muteUnknown.compactWord, "Mute unknown")
        XCTAssertEqual(muteUnknown.stateSymbolName, "questionmark.circle.fill")
        XCTAssertEqual(ReceiverStateCatalog.receivingMuteUnknown.iconState, .muteUnknown)
        XCTAssertEqual(MenuBarIconState.muteUnknown.shortLabel, "Mute unknown")
        XCTAssertTrue(MenuBarIconState.muteUnknown.accessibilityLabel.contains("Mute unknown"))
        XCTAssertTrue(muteUnknown.accessibilitySummary.contains("Mute unknown"))
        XCTAssertTrue(muteUnknown.muteControl.buttonTargetMuted)

        // Muted -> crossed mic + "Muted", no waves.
        let muted = IslandModel.from(ReceiverStateCatalog.receivingSenderMuted)
        XCTAssertTrue(muted.isVisible)
        XCTAssertEqual(muted.visualState, .muted)
        XCTAssertFalse(muted.showsLiveWaves)
        XCTAssertEqual(muted.compactWord, "Muted")
        XCTAssertEqual(muted.stateSymbolName, "mic.slash.fill")
        XCTAssertTrue(muted.muteControl.isMuted)
        XCTAssertTrue(muted.muteControl.canToggle)

        // Paused states -> pause sign + "Paused", no waves, plain catalog title preserved.
        for pausedModel in [
            ReceiverStateCatalog.pausedInterrupted,
            ReceiverStateCatalog.pausedNeedsForeground,
            ReceiverStateCatalog.pausedMicrophoneCovered,
            ReceiverStateCatalog.pausedNoInput,
            ReceiverStateCatalog.pausedStarting,
            ReceiverStateCatalog.pausedRecovering,
        ] {
            let island = IslandModel.from(pausedModel)
            XCTAssertTrue(island.isVisible)
            XCTAssertFalse(island.showsLiveWaves)
            XCTAssertEqual(island.compactWord, "Paused")
            XCTAssertEqual(island.stateSymbolName, "pause.circle.fill")
            XCTAssertEqual(island.statusTitle, pausedModel.connectionStateTitle)
        }

        // Reconnecting / Connecting states -> reconnect sign + word, mute disabled with reason.
        for stalledModel in [
            ReceiverStateCatalog.stalledMissingAudio,
            ReceiverStateCatalog.stalledMissingControl,
            ReceiverStateCatalog.stalledRecovering,
        ] {
            let island = IslandModel.from(stalledModel)
            XCTAssertTrue(island.isVisible)
            XCTAssertEqual(island.visualState, .reconnecting(isInitialConnect: false))
            XCTAssertFalse(island.showsLiveWaves)
            XCTAssertEqual(island.compactWord, "Reconnecting")
            XCTAssertFalse(island.muteControl.canToggle)
            XCTAssertNotNil(island.muteControl.disabledReason)
        }

        let connecting = IslandModel.from(ReceiverStateCatalog.connectingVerifying)
        XCTAssertEqual(connecting.visualState, .reconnecting(isInitialConnect: true))
        XCTAssertEqual(connecting.compactWord, "Connecting")
        XCTAssertFalse(connecting.muteControl.canToggle)
        XCTAssertNotNil(connecting.muteControl.disabledReason)

        // Output problem during active session -> warning sign + "No Output", no fake live waves!
        let bhMissing = IslandModel.from(ReceiverStateCatalog.blackHoleMissing)
        XCTAssertTrue(bhMissing.isVisible)
        XCTAssertEqual(bhMissing.visualState, .outputProblem)
        XCTAssertFalse(bhMissing.showsLiveWaves)
        XCTAssertEqual(bhMissing.compactWord, "No Output")
    }

    // MARK: - 2. Real-Audio Wave Engine (Flat Silence, No Synthetic Motion, Change Gating)

    func testWaveEngineSilenceIsStrictlyFlatAndStopsRedrawing() {
        var engine = IslandWaveEngine()

        // Pure silence (-120 dBFS and floor -56 dBFS) stays flat 0.0 with zero redraws.
        for _ in 0..<20 {
            let res = engine.ingest(dbfs: -120.0, active: true)
            XCTAssertEqual(res.bars, Array(repeating: 0.0, count: IslandWaveEngine.barCount))
            XCTAssertFalse(res.didChange, "Silence must never trigger synthetic redraws")
            XCTAssertTrue(res.isSilent)
        }
        XCTAssertEqual(engine.ingest(dbfs: -56.0, active: true).isSilent, true)
        XCTAssertFalse(engine.ingest(dbfs: .nan, active: true).didChange)

        // Real loud audio (-14 dBFS, typical 440 Hz tone / voice) rises symmetrically from centre outward!
        let step1 = engine.ingest(dbfs: -14.0, active: true)
        XCTAssertTrue(step1.didChange)
        XCTAssertFalse(step1.isSilent)
        XCTAssertGreaterThan(step1.bars[3], 0.4, "Centre bar must react on first non-silent sample")
        XCTAssertEqual(step1.bars[0], 0.0, "Outer edge waits for real delay-line propagation")

        for _ in 0..<6 {
            _ = engine.ingest(dbfs: -14.0, active: true)
        }
        // Centre bar is tallest and symmetric around index 3.
        XCTAssertGreaterThan(engine.bars[3], engine.bars[2])
        XCTAssertEqual(engine.bars[2], engine.bars[4], accuracy: 0.001)
        XCTAssertEqual(engine.bars[1], engine.bars[5], accuracy: 0.001)
        XCTAssertEqual(engine.bars[0], engine.bars[6], accuracy: 0.001)

        // Constant steady level eventually stabilizes so `didChange` becomes false (no needless redraws!).
        var stableCount = 0
        for _ in 0..<30 {
            if !engine.ingest(dbfs: -14.0, active: true).didChange {
                stableCount += 1
            }
        }
        XCTAssertGreaterThan(stableCount, 10, "Steady unchanged sound must stop triggering redraws")

        // Return to silence -> decays cleanly to exact 0.0 and stops redrawing.
        var becameFlat = false
        for _ in 0..<40 {
            let r = engine.ingest(dbfs: -120.0, active: true)
            if r.isSilent && !r.didChange {
                becameFlat = true
                break
            }
        }
        XCTAssertTrue(becameFlat)
        XCTAssertEqual(engine.bars, Array(repeating: 0.0, count: IslandWaveEngine.barCount))

        // Inactive (muted/hidden) resets immediately in one step.
        _ = engine.ingest(dbfs: -10.0, active: true)
        let muteReset = engine.ingest(dbfs: -10.0, active: false)
        XCTAssertTrue(muteReset.didChange)
        XCTAssertTrue(muteReset.isSilent)
        XCTAssertEqual(muteReset.bars, Array(repeating: 0.0, count: IslandWaveEngine.barCount))
    }

    // MARK: - 3. Top-Edge Positioning & Jump Desktop Resolution Changes

    func testGeometryCalculatorHandlesJumpResolutionsNotchesAndDragging() {
        let smallSize = CGSize(width: 96, height: 32)
        let largeSize = CGSize(width: 324, height: 148)

        // 1. Standard 1920x1080 display with 25 pt menu bar -> top centre below menu bar.
        let screen1080 = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let visible1080 = CGRect(x: 0, y: 0, width: 1920, height: 1055)
        let centredSmall = IslandGeometryCalculator.panelFrame(
            panelSize: smallSize,
            screenFrame: screen1080,
            visibleFrame: visible1080,
            horizontalRatio: 0.5
        )
        XCTAssertEqual(centredSmall.midX, 960, accuracy: 1.0)
        XCTAssertEqual(centredSmall.maxY, 1055 - IslandGeometryCalculator.topMargin, accuracy: 1.0)

        // Expanding keeps top edge locked and horizontal centre intact.
        let centredLarge = IslandGeometryCalculator.panelFrame(
            panelSize: largeSize,
            screenFrame: screen1080,
            visibleFrame: visible1080,
            horizontalRatio: 0.5
        )
        XCTAssertEqual(centredLarge.midX, 960, accuracy: 1.0)
        XCTAssertEqual(centredLarge.maxY, centredSmall.maxY, accuracy: 1.0)

        // 2. Dragged near right edge, then Jump Desktop shrinks resolution to iPad 11" scaled (1194x834).
        let draggedX = IslandGeometryCalculator.clampedOriginX(5000, panelWidth: smallSize.width, visibleFrame: visible1080)
        let ratio = IslandGeometryCalculator.horizontalRatio(forOriginX: draggedX, panelWidth: smallSize.width, visibleFrame: visible1080)
        XCTAssertEqual(ratio, 1.0, accuracy: 0.001)

        let jumpScreen = CGRect(x: 0, y: 0, width: 1194, height: 834)
        let jumpVisible = CGRect(x: 0, y: 0, width: 1194, height: 809)
        let adaptedLarge = IslandGeometryCalculator.panelFrame(
            panelSize: largeSize,
            screenFrame: jumpScreen,
            visibleFrame: jumpVisible,
            horizontalRatio: ratio
        )
        XCTAssertLessThanOrEqual(adaptedLarge.maxX, jumpVisible.maxX - IslandGeometryCalculator.horizontalEdgeMargin + 0.5)
        XCTAssertGreaterThanOrEqual(adaptedLarge.minX, jumpVisible.minX + IslandGeometryCalculator.horizontalEdgeMargin - 0.5)

        // 3. Notched display in full-screen mode (menu bar hidden, safeAreaTop = 37).
        let notchScreen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let notchedFrame = IslandGeometryCalculator.panelFrame(
            panelSize: smallSize,
            screenFrame: notchScreen,
            visibleFrame: notchScreen,
            safeAreaTop: 37,
            horizontalRatio: 0.5
        )
        XCTAssertEqual(notchedFrame.maxY, 982 - 37 - IslandGeometryCalculator.topMargin, accuracy: 1.0)
    }

    // MARK: - 4. Headless 1x & 2x Light & Dark Screenshot Suite

    @MainActor
    func testRenderFloatingIslandStatesAt1xAnd2xLightAndDark() throws {
        let outputDir: URL
        let keepOutput: Bool
        if let configured = ProcessInfo.processInfo.environment["MICLINK_ISLAND_RENDER_DIR"],
           !configured.isEmpty
        {
            outputDir = URL(fileURLWithPath: configured, isDirectory: true)
            keepOutput = true
        } else {
            outputDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skymic-island-renders-\(UUID().uuidString)", isDirectory: true)
            keepOutput = false
        }

        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer {
            if !keepOutput {
                try? FileManager.default.removeItem(at: outputDir)
            }
        }

        let liveSpeakingBars = IslandWaveEngine.previewBars(forDBFS: -15.0)
        let flatBars = Array(repeating: 0.0, count: IslandWaveEngine.barCount)

        let mutePendingModel = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .running,
            connection: .receiving(senderMuted: false),
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: ReceiverStateCatalog.receivingLive.telemetry,
            muteControl: RemoteMuteControlState(
                isMuted: false,
                isPending: true,
                pendingDesiredMuted: true,
                canToggle: true,
                disabledReason: nil,
                errorMessage: nil
            )
        )

        let muteErrorModel = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .running,
            connection: .receiving(senderMuted: false),
            muteStateUnknown: true,
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: ReceiverStateCatalog.receivingLive.telemetry,
            muteControl: RemoteMuteControlState(
                isMuted: false,
                isMuteUnknown: true,
                isPending: false,
                pendingDesiredMuted: nil,
                canToggle: true,
                disabledReason: nil,
                errorMessage: ReceiverMuteError.timedOut(desiredMuted: true).displayText
            )
        )

        let muteUnknownContradictionModel = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .running,
            connection: .receiving(senderMuted: true),
            controlDelayed: false,
            muteStateUnknown: true,
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: ReceiverStateCatalog.receivingLive.telemetry
        )

        let scenarios: [(slug: String, model: MacReceiverModel, bars: [Double])] = [
            ("live-speaking", ReceiverStateCatalog.receivingLive, liveSpeakingBars),
            ("live-silent", ReceiverStateCatalog.receivingLive, flatBars),
            ("live-impaired", ReceiverStateCatalog.receivingImpairedPath, liveSpeakingBars),
            ("muted", ReceiverStateCatalog.receivingSenderMuted, flatBars),
            ("mute-unknown-speaking", muteUnknownContradictionModel, liveSpeakingBars),
            ("mute-unknown-silent", ReceiverStateCatalog.receivingMuteUnknown, flatBars),
            ("mute-pending", mutePendingModel, liveSpeakingBars),
            ("mute-timeout-error", muteErrorModel, liveSpeakingBars),
            ("paused-interrupted", ReceiverStateCatalog.pausedInterrupted, flatBars),
            ("paused-needs-foreground", ReceiverStateCatalog.pausedNeedsForeground, flatBars),
            ("reconnecting-stalled", ReceiverStateCatalog.stalledRecovering, flatBars),
            ("connecting-verifying", ReceiverStateCatalog.connectingVerifying, flatBars),
            ("output-blackhole-missing", ReceiverStateCatalog.blackHoleMissing, flatBars),
        ]

        var writtenCount = 0
        for scenario in scenarios {
            let island = IslandModel.from(scenario.model)
            XCTAssertTrue(island.isVisible, "Scenario \(scenario.slug) must be visible")

            for isExpanded in [false, true] {
                let sizeTag = isExpanded ? "large" : "small"
                for backdrop in FloatingIslandPreviewFrame.Backdrop.allCases {
                    for scale in [1.0, 2.0] {
                        let scaleTag = scale == 1.0 ? "1x" : "2x"
                        let filename = "\(scenario.slug)-\(sizeTag)-\(backdrop.rawValue)-\(scaleTag).png"
                        let view = FloatingIslandPreviewFrame(
                            model: island,
                            isExpanded: isExpanded,
                            waveBars: scenario.bars,
                            backdrop: backdrop
                        )
                        try renderPNG(
                            view,
                            scale: scale,
                            appearance: backdrop == .dark ? .darkAqua : .aqua,
                            to: outputDir.appendingPathComponent(filename)
                        )
                        writtenCount += 1
                    }
                }
            }
        }

        XCTAssertEqual(writtenCount, scenarios.count * 8)
    }

    @MainActor
    private func renderPNG<V: View>(
        _ view: V,
        scale: CGFloat,
        appearance name: NSAppearance.Name,
        to url: URL
    ) throws {
        var cgImage: CGImage?
        let renderBlock = {
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            cgImage = renderer.cgImage
        }
        if let appearance = NSAppearance(named: name) {
            appearance.performAsCurrentDrawingAppearance(renderBlock)
        } else {
            renderBlock()
        }

        let image = try XCTUnwrap(cgImage, "ImageRenderer returned nil for \(url.lastPathComponent)")
        XCTAssertGreaterThan(image.width, 100)
        XCTAssertGreaterThan(image.height, 60)

        let rep = NSBitmapImageRep(cgImage: image)
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(pngData.count, 500)
        try pngData.write(to: url, options: .atomic)
    }

    // MARK: - VoiceOver Collapse Header, Disabled Mute State & Mute Unknown Accessibility

    @MainActor
    func testVoiceOverHeaderCollapseDisabledMuteAndMuteUnknownLabels() {
        // 1. Expanded header exposes explicit VoiceOver collapse button label/hint and invokes collapse callback.
        XCTAssertEqual(FloatingIslandView.expandedHeaderCollapseLabel, "Collapse SkyMic island")
        XCTAssertFalse(FloatingIslandView.expandedHeaderCollapseHint.isEmpty)

        // 2. Disabled mute controls expose non-toggleable state + announce exact reason (never misleadingly enabled).
        let stalledModel = IslandModel.from(ReceiverStateCatalog.stalledMissingAudio)
        XCTAssertFalse(stalledModel.muteControl.canToggle)
        let stalledMuteLabel = FloatingIslandView.muteButtonAccessibilityLabel(for: stalledModel.muteControl)
        XCTAssertTrue(stalledMuteLabel.contains("Mute"), "Expected Mute in \(stalledMuteLabel)")
        XCTAssertTrue(stalledMuteLabel.lowercased().contains("stalled"), "Expected disabled reason in \(stalledMuteLabel)")

        let pendingCtrl = RemoteMuteControlState(isMuted: false, isPending: true, pendingDesiredMuted: true, canToggle: true)
        let pendingMuteLabel = FloatingIslandView.muteButtonAccessibilityLabel(for: pendingCtrl)
        XCTAssertTrue(pendingMuteLabel.contains("Muting…"))
        XCTAssertTrue(pendingMuteLabel.contains("Waiting for device confirmation"))

        // 3. Mute unknown exposes "Mute unknown" in compact, expanded, menu bar, and VoiceOver summaries.
        let unknownModel = IslandModel.from(ReceiverStateCatalog.receivingMuteUnknown)
        XCTAssertEqual(unknownModel.visualState, .muteUnknown)
        XCTAssertEqual(unknownModel.statusBadge, "Mute unknown")
        XCTAssertTrue(unknownModel.accessibilitySummary.contains("Mute unknown"))
        XCTAssertEqual(MenuBarIconState.muteUnknown.shortLabel, "Mute unknown")
        XCTAssertTrue(MenuBarIconState.muteUnknown.accessibilityLabel.contains("Mute unknown"))

        // 4. Both compact and expanded FloatingIslandView render cleanly under AppKit host with native VoiceOver Buttons.
        for (model, expanded) in [
            (stalledModel, true),
            (unknownModel, false),
            (unknownModel, true),
        ] {
            let state = FloatingIslandViewState(model: model, isExpanded: expanded, reduceMotion: true)
            let host = NSHostingView(
                rootView: FloatingIslandView(viewState: state, handlesPointerEventsInHost: true)
            )
            host.frame = NSRect(x: 0, y: 0, width: 324, height: expanded ? 180 : 40)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 60)
            XCTAssertGreaterThan(host.fittingSize.height, 28)
        }
    }

    func testDeviceKindWordingFitsIPhoneAndIPadWithoutHardcodingIPad() {
        let iphone = PairedDeviceSummary(revision: UUID(), name: "iPhone 16 Pro")
        let mutedModel = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .running,
            connection: .receiving(senderMuted: true),
            pairedDevice: iphone
        )
        XCTAssertEqual(mutedModel.connectionStateTitle, "Muted on Device")
        XCTAssertFalse(mutedModel.connectionStateTitle.contains("iPad"))
        XCTAssertFalse(MenuBarIconState.senderMuted.accessibilityLabel.contains("iPad"))

        let pausedModel = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .running,
            connection: .paused(.interrupted(nil)),
            pairedDevice: iphone
        )
        XCTAssertEqual(pausedModel.connectionStateTitle, "Paused on Device")
        XCTAssertFalse(pausedModel.connectionStateTitle.contains("iPad"))
        XCTAssertFalse(MenuBarIconState.paused.accessibilityLabel.contains("iPad"))
        XCTAssertFalse(
            pausedModel.connectionStateSubtitle?.localizedCaseInsensitiveContains("siri") ?? false,
            "Generic paused subtitle must not guess Siri when cause is unknown"
        )
    }

    @MainActor
    func testPausedAndOutputUnavailableDisableUnmuteButKeepMuteEnabled() {
        // 1. Paused + muted -> Unmute disabled with true general text; Mute while paused + unmuted stays enabled.
        let pausedMutedCtrl = RemoteMuteControlState.defaultFor(
            asleep: false,
            connection: .paused(.interrupted(nil)),
            output: .running,
            outputDeviceName: "SkyMic",
            isMuted: true
        )
        XCTAssertFalse(pausedMutedCtrl.buttonTargetMuted)
        XCTAssertFalse(pausedMutedCtrl.canToggle)
        XCTAssertEqual(pausedMutedCtrl.disabledReason, "Microphone is paused on device")
        XCTAssertFalse(pausedMutedCtrl.disabledReason?.localizedCaseInsensitiveContains("siri") ?? false)
        XCTAssertFalse(pausedMutedCtrl.disabledReason?.localizedCaseInsensitiveContains("call") ?? false)
        let pausedA11y = FloatingIslandView.muteButtonAccessibilityLabel(for: pausedMutedCtrl)
        XCTAssertTrue(pausedA11y.contains("Unmute"))
        XCTAssertTrue(pausedA11y.contains("Microphone is paused on device"))

        let pausedUnmutedCtrl = RemoteMuteControlState.defaultFor(
            asleep: false,
            connection: .paused(.interrupted(nil)),
            output: .running,
            outputDeviceName: "SkyMic",
            isMuted: false
        )
        XCTAssertTrue(pausedUnmutedCtrl.buttonTargetMuted)
        XCTAssertTrue(pausedUnmutedCtrl.canToggle)
        XCTAssertNil(pausedUnmutedCtrl.disabledReason)

        // 2. Output missing + muted -> Unmute disabled with output reason; Output missing + unmuted -> Mute stays enabled.
        let outputMissingMuted = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .deviceMissing,
            outputDeviceName: "SkyMic",
            connection: .receiving(senderMuted: true),
            pairedDevice: ReceiverStateCatalog.pairedDevice
        )
        XCTAssertFalse(outputMissingMuted.muteControl.buttonTargetMuted)
        XCTAssertFalse(outputMissingMuted.muteControl.canToggle)
        XCTAssertEqual(outputMissingMuted.muteControl.disabledReason, "SkyMic output is not available")

        let outputMissingUnmuted = ReceiverStateCatalog.blackHoleMissing
        XCTAssertTrue(outputMissingUnmuted.muteControl.buttonTargetMuted)
        XCTAssertTrue(outputMissingUnmuted.muteControl.canToggle)
        XCTAssertNil(outputMissingUnmuted.muteControl.disabledReason)
    }

    @MainActor
    func testRenderPausedAndMutedIslandSnapshot() throws {
        let outputDir: URL
        let keepOutput: Bool
        if let configured = ProcessInfo.processInfo.environment["SKYMIC_R04C_SHOTS_DIR"],
           !configured.isEmpty
        {
            outputDir = URL(fileURLWithPath: configured, isDirectory: true)
            keepOutput = true
        } else {
            outputDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skymic-r04c-island-\(UUID().uuidString)", isDirectory: true)
            keepOutput = false
        }
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer {
            if !keepOutput {
                try? FileManager.default.removeItem(at: outputDir)
            }
        }

        let flatBars = Array(repeating: 0.0, count: IslandWaveEngine.barCount)
        let pausedMutedCtrl = RemoteMuteControlState.defaultFor(
            asleep: false,
            connection: .paused(.interrupted(nil)),
            output: .running,
            outputDeviceName: "SkyMic",
            isMuted: true
        )
        let pausedMutedModel = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .running,
            outputDeviceName: "SkyMic",
            connection: .paused(.interrupted(nil)),
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: ReceiverStateCatalog.pausedInterrupted.telemetry,
            muteControl: pausedMutedCtrl
        )
        let pausedIsland = IslandModel.from(pausedMutedModel)
        XCTAssertFalse(pausedIsland.muteControl.canToggle)
        XCTAssertFalse(pausedIsland.muteControl.buttonTargetMuted)

        try renderPNG(
            FloatingIslandPreviewFrame(model: pausedIsland, isExpanded: true, waveBars: flatBars, backdrop: .dark),
            scale: 2.0,
            appearance: .darkAqua,
            to: outputDir.appendingPathComponent("mac-island-paused-muted-large-dark.png")
        )
        try renderPNG(
            FloatingIslandPreviewFrame(model: pausedIsland, isExpanded: true, waveBars: flatBars, backdrop: .light),
            scale: 2.0,
            appearance: .aqua,
            to: outputDir.appendingPathComponent("mac-island-paused-muted-large-light.png")
        )

        let outputMissingMuted = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .deviceMissing,
            outputDeviceName: "SkyMic",
            connection: .receiving(senderMuted: true),
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: ReceiverStateCatalog.blackHoleMissing.telemetry
        )
        let missingIsland = IslandModel.from(outputMissingMuted)
        XCTAssertFalse(missingIsland.muteControl.canToggle)
        try renderPNG(
            FloatingIslandPreviewFrame(model: missingIsland, isExpanded: true, waveBars: flatBars, backdrop: .dark),
            scale: 2.0,
            appearance: .darkAqua,
            to: outputDir.appendingPathComponent("mac-island-output-missing-muted-large-dark.png")
        )
    }
}
