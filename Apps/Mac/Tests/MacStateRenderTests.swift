// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import MicLinkCore
import SwiftUI
import XCTest

final class MacStateRenderTests: XCTestCase {

    // MARK: - Model & Receiver State Coverage

    func testEveryMenuBarIconStateIsCoveredByCatalog() {
        let catalogIcons = Set(ReceiverStateCatalog.allPopoverStates.map(\.model.iconState))
        XCTAssertEqual(catalogIcons, Set(MenuBarIconState.allCases))
    }

    func testPairingCodesUseValidCrockfordAlphabetAndPasteFormat() {
        let allowed = CharacterSet(charactersIn: "0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        for sheet in [ReceiverStateCatalog.pairingActive, ReceiverStateCatalog.pairingReplacingDevice] {
            guard case let .active(endpoint, code, remainingSeconds) = sheet.status else {
                XCTFail("Expected active pairing state")
                continue
            }
            let stripped = code.replacingOccurrences(of: "-", with: "")
            XCTAssertEqual(stripped.count, Timing.pairingCodeLength)
            XCTAssertTrue(stripped.unicodeScalars.allSatisfy { allowed.contains($0) })
            XCTAssertEqual(sheet.pasteText, "\(endpoint) \(code)")
            XCTAssertGreaterThan(remainingSeconds, 0)
            XCTAssertNotNil(sheet.formattedRemainingTime)
        }
    }

    func testMachineStateMappingCoversIdleListenerOutputViolationsAndAsleep() {
        var idleState = MachineState()
        idleState.listener = ReceiverStateCatalog.defaultListener
        idleState.output = .stopped
        let mappedIdle = MacReceiverModel.from(
            machineState: idleState,
            pairedDevice: ReceiverStateCatalog.pairedDeviceIdle,
            telemetry: AudioLinkTelemetry(levelDBFS: -12, roundTripMs: 25, jitterMs: 2, packetLossPercent: 0),
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: 1_000
        )
        XCTAssertEqual(mappedIdle.connection, .idle)
        XCTAssertEqual(mappedIdle.telemetry, .empty, "Idle must clear all levels and statistics")
        XCTAssertEqual(mappedIdle.iconState, .waiting)

        var violationState = idleState
        violationState.violations = 2
        violationState.message = "Media path moved off Tailscale."
        let mappedViolation = MacReceiverModel.from(
            machineState: violationState,
            pairedDevice: ReceiverStateCatalog.pairedDeviceIdle,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: 2_000
        )
        XCTAssertEqual(mappedViolation.iconState, .attention)
        XCTAssertEqual(mappedViolation.connectionStateTitle, "Connection Blocked")
        XCTAssertEqual(
            mappedViolation.boundaryViolationNotice,
            "SkyMic closed 2 connections because they were no longer running over Tailscale."
        )
        XCTAssertEqual(
            ReceiverStateCatalog.boundaryViolation.boundaryViolationNotice,
            "SkyMic closed the connection because it was no longer running over Tailscale."
        )

        var missingOutputState = idleState
        missingOutputState.output = .deviceMissing
        let mappedMissingOutput = MacReceiverModel.from(
            machineState: missingOutputState,
            pairedDevice: ReceiverStateCatalog.pairedDeviceIdle,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: 3_000
        )
        XCTAssertEqual(mappedMissingOutput.iconState, .attention)
        XCTAssertEqual(mappedMissingOutput.connectionStateTitle, "SkyMic Not Found")

        let mappedMissingBlackHole = MacReceiverModel.from(
            machineState: missingOutputState,
            pairedDevice: ReceiverStateCatalog.pairedDeviceIdle,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: true,
            outputDeviceName: "BlackHole 2ch",
            nowMs: 3_000
        )
        XCTAssertEqual(mappedMissingBlackHole.connectionStateTitle, "BlackHole 2ch Not Found")

        let receivingSkyMic = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .running,
            outputDeviceName: "SkyMic",
            connection: .receiving(senderMuted: false),
            pairedDevice: ReceiverStateCatalog.pairedDevice
        )
        XCTAssertEqual(receivingSkyMic.connectionStateSubtitle, "Playing into SkyMic.")
        XCTAssertEqual(receivingSkyMic.menuBarAccessibilityLabel, "SkyMic: Receiving audio into SkyMic")

        let receivingBlackHole = MacReceiverModel(
            listener: ReceiverStateCatalog.defaultListener,
            output: .running,
            outputDeviceName: "BlackHole 2ch",
            connection: .receiving(senderMuted: false),
            pairedDevice: ReceiverStateCatalog.pairedDevice
        )
        XCTAssertEqual(receivingBlackHole.connectionStateSubtitle, "Playing into BlackHole 2ch.")
        XCTAssertEqual(receivingBlackHole.menuBarAccessibilityLabel, "SkyMic: Receiving audio into BlackHole 2ch")

        var portConflictState = idleState
        portConflictState.listener = .portInUse(Timing.defaultPort)
        let mappedPortConflict = MacReceiverModel.from(
            machineState: portConflictState,
            pairedDevice: ReceiverStateCatalog.pairedDeviceIdle,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: 4_000
        )
        XCTAssertEqual(mappedPortConflict.iconState, .attention)
        XCTAssertEqual(mappedPortConflict.connectionStateTitle, "Port 47611 In Use")

        var asleepState = idleState
        asleepState.asleep = true
        asleepState.listener = .stopped
        let mappedAsleep = MacReceiverModel.from(
            machineState: asleepState,
            pairedDevice: ReceiverStateCatalog.pairedDeviceIdle,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: 20_000
        )
        XCTAssertEqual(mappedAsleep.iconState, .asleep)
        XCTAssertEqual(mappedAsleep.connectionStateTitle, "Asleep")
    }

    func testPlainCopyFixturesAndDefaultNativeControls() {
        XCTAssertFalse(
            EnvironmentValues().usesOffscreenControlFallbacks,
            "Live app must default to standard macOS controls"
        )
        XCTAssertEqual(ReceiverStateCatalog.pairedDevice.name, "iPad Pro")
        XCTAssertEqual(ReceiverStateCatalog.pairedDeviceIdle.name, "iPad Pro")
        XCTAssertEqual(ReceiverStateCatalog.microphonePermissionNeeded.connectionStateTitle, "Permission Needed")
        XCTAssertNil(ReceiverStateCatalog.microphonePermissionNeeded.connectionStateSubtitle)
        XCTAssertEqual(ReceiverStateCatalog.microphonePermissionDenied.connectionStateTitle, "Permission Needed")
        XCTAssertNil(ReceiverStateCatalog.microphonePermissionDenied.connectionStateSubtitle)
    }

    func testOutputProblemNeverClaimsLivePlayout() {
        XCTAssertFalse(ReceiverStateCatalog.blackHoleMissing.showsLiveAudioLevel)
        XCTAssertFalse(ReceiverStateCatalog.outputFailed.showsLiveAudioLevel)
        XCTAssertFalse(ReceiverStateCatalog.blackHoleMissing.connectionStateSubtitle?.contains("Playing into") ?? false)
        XCTAssertFalse(ReceiverStateCatalog.outputFailed.connectionStateSubtitle?.contains("Playing into") ?? false)
        XCTAssertFalse(ReceiverStateCatalog.startingUp.canStartPairing)
        XCTAssertFalse(ReceiverStateCatalog.asleep.canStartPairing)
        XCTAssertFalse(ReceiverStateCatalog.tailscaleUnavailable.canStartPairing)
        XCTAssertFalse(ReceiverStateCatalog.portInUse.canStartPairing)
        XCTAssertTrue(ReceiverStateCatalog.waitingForDevice.canStartPairing)
    }

    func testRecoveringPauseAndDelayedControlStallCauseMapping() {
        // 1. `recovering` maps explicitly to `.recovering` (never falling back to `.interrupted`).
        XCTAssertEqual(SenderPauseReason(captureStateName: CaptureStateWireName.name(for: .recovering)), .recovering)
        XCTAssertEqual(ReceiverStateCatalog.pausedRecovering.connection, .paused(.recovering))
        XCTAssertEqual(ReceiverStateCatalog.pausedRecovering.connectionStateTitle, "Restarting Microphone")
        XCTAssertEqual(ReceiverStateCatalog.pausedRecovering.statusBadgeText, "Paused")

        // 2. Drive a real ReceiverMachine through
        //    verified running link -> 3000 ms late control (impaired, still receiving!) ->
        //    1500 ms missing audio (stalled with authoritative .missingAudio even though lastSnapshot is old!).
        var receiver = ReceiverMachine()
        let rev = ReceiverStateCatalog.pairedDeviceRevision
        let peer = DeviceID(bytes: Array(UInt8(0x10)..<UInt8(0x20)))!
        let boundary = LinkBoundary(local: ReceiverStateCatalog.defaultAddress, remote: "100.100.42.19", index: 12)
        let linkID = UUID()
        let ticket = UUID()
        let session = UUID()
        let sdp = Data("v=0\r\n".utf8)

        _ = receiver.step(.credential(active: rev), nowMs: 1_000, newID: UUID.init)
        _ = receiver.step(.boot(Timing.defaultPort), nowMs: 1_000, newID: UUID.init)
        _ = receiver.step(.listener(token: receiver.state.listenerToken, ReceiverStateCatalog.defaultListener, invalidLinks: []), nowMs: 1_010, newID: UUID.init)
        _ = receiver.step(.offer(id: linkID, ticket: ticket, peer: peer, revision: rev, session: session, boundary: boundary, sdp: sdp), nowMs: 1_020, newID: UUID.init)
        let epoch = receiver.state.epoch
        _ = receiver.step(.link(epoch: epoch, id: linkID, .created(.success(()))), nowMs: 1_030, newID: UUID.init)
        _ = receiver.step(.link(epoch: epoch, id: linkID, .answerReady(ticket: ticket, revision: rev, .success(sdp))), nowMs: 1_040, newID: UUID.init)
        _ = receiver.step(.output(token: receiver.state.outputToken, .running), nowMs: 1_050, newID: UUID.init)
        _ = receiver.step(.link(epoch: epoch, id: linkID, .transport(iceConnected: true, dtlsConnected: true, selected: boundary)), nowMs: 1_060, newID: UUID.init)
        _ = receiver.step(.link(epoch: epoch, id: linkID, .channelOpen), nowMs: 1_070, newID: UUID.init)
        _ = receiver.step(.link(epoch: epoch, id: linkID, .control(.state(seq: 1, ack: 1, capture: "running", muted: false, muteRev: 0))), nowMs: 1_080, newID: UUID.init)
        _ = receiver.step(.link(epoch: epoch, id: linkID, .packets(1)), nowMs: 1_090, newID: UUID.init)

        // Keep audio flowing past the 3000 ms sender deadline (lastSnapshot = 1_080 -> due = 4_080).
        _ = receiver.step(.link(epoch: epoch, id: linkID, .packets(10)), nowMs: 2_300, newID: UUID.init)
        _ = receiver.step(.link(epoch: epoch, id: linkID, .packets(20)), nowMs: 3_600, newID: UUID.init)
        let senderAlarm = receiver.state.alarms.first { $0.kind == .sender && $0.link == linkID }!
        _ = receiver.step(.fired(epoch: epoch, senderAlarm), nowMs: senderAlarm.dueMs, newID: UUID.init)

        let impairedModel = MacReceiverModel.from(
            receiver: receiver,
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: ReceiverStateCatalog.receivingImpairedPath.telemetry,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: senderAlarm.dueMs + 100
        )
        XCTAssertTrue(impairedModel.controlDelayed)
        XCTAssertTrue(impairedModel.muteStateUnknown)
        XCTAssertEqual(impairedModel.connection, .receiving(senderMuted: false))
        XCTAssertEqual(impairedModel.iconState, .muteUnknown)
        XCTAssertEqual(impairedModel.connectionStateTitle, "Mute unknown")
        XCTAssertEqual(impairedModel.statusBadgeText, "Mute unknown")
        XCTAssertEqual(impairedModel.statusTone, .caution)
        XCTAssertTrue(impairedModel.showsLiveAudioLevel)
        XCTAssertTrue(impairedModel.connectionStateSubtitle?.contains("delayed") ?? false)

        // Now audio stops at 3_600 + 1_500 = 5_100 while lastSnapshot is 4_020 ms old (> 3_000 ms)!
        // Must expose `.stalled(.missingAudio, ...)` rather than misattributing to `.missingControl`!
        let audioAlarm = receiver.state.alarms.first { $0.kind == .audio && $0.link == linkID }!
        _ = receiver.step(.fired(epoch: epoch, audioAlarm), nowMs: audioAlarm.dueMs, newID: UUID.init)
        XCTAssertEqual(receiver.activeStallCause, .missingAudio)

        let stalledAudioModel = MacReceiverModel.from(
            receiver: receiver,
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: ReceiverStateCatalog.stalledMissingAudio.telemetry,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: audioAlarm.dueMs + 500
        )
        XCTAssertEqual(stalledAudioModel.connection, .stalled(.missingAudio, dropSecondsRemaining: 60))
        XCTAssertEqual(stalledAudioModel.connectionStateTitle, "Audio Stalled")

        // Recovering via `recovering` verified pause clears controlDelayed and maps `.paused(.recovering)`!
        _ = receiver.step(.link(epoch: epoch, id: linkID, .control(.state(seq: 2, ack: 1, capture: "recovering", muted: false, muteRev: 0))), nowMs: audioAlarm.dueMs + 1_000, newID: UUID.init)
        let pausedRecModel = MacReceiverModel.from(
            receiver: receiver,
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: audioAlarm.dueMs + 1_100
        )
        XCTAssertFalse(pausedRecModel.controlDelayed)
        XCTAssertEqual(pausedRecModel.connection, .paused(.recovering))
        XCTAssertEqual(pausedRecModel.connectionStateTitle, "Restarting Microphone")

        // Missing control while paused exposes `.stalled(.missingControl, ...)`!
        let pausedSenderAlarm = receiver.state.alarms.first { $0.kind == .sender && $0.link == linkID }!
        _ = receiver.step(.fired(epoch: epoch, pausedSenderAlarm), nowMs: pausedSenderAlarm.dueMs, newID: UUID.init)
        XCTAssertEqual(receiver.activeStallCause, .missingControl)
        let stalledControlModel = MacReceiverModel.from(
            receiver: receiver,
            pairedDevice: ReceiverStateCatalog.pairedDevice,
            telemetry: .empty,
            microphonePermission: .granted,
            launchAtLogin: true,
            nowMs: pausedSenderAlarm.dueMs + 100
        )
        XCTAssertEqual(stalledControlModel.connection, .stalled(.missingControl, dropSecondsRemaining: 60))
        XCTAssertEqual(stalledControlModel.connectionStateTitle, "Connection Stalled")
    }

    // MARK: - Headless ImageRenderer Export

    @MainActor
    func testRenderAllReceiverStatesToPNG() throws {
        let outputDir: URL
        let keepOutput: Bool
        if let configuredPath = ProcessInfo.processInfo.environment["MICLINK_RENDER_DIR"],
           !configuredPath.isEmpty {
            outputDir = URL(fileURLWithPath: configuredPath, isDirectory: true)
            keepOutput = true
        } else {
            outputDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("miclink-mac-states-\(UUID().uuidString)", isDirectory: true)
            keepOutput = false
        }

        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer {
            if !keepOutput {
                try? FileManager.default.removeItem(at: outputDir)
            }
        }

        // 01: Menu bar icon catalog (Light & Dark strips + legend)
        try renderPNG(
            SheetPreviewFrame(colorScheme: .light) {
                MenuBarIconCatalogView()
            },
            appearance: .aqua,
            to: outputDir.appendingPathComponent("01-menubar-icons.png")
        )

        // 02..26: Every receiver popover state (Light mode)
        for entry in ReceiverStateCatalog.allPopoverStates {
            try renderPNG(
                MenuBarStatePreviewFrame(model: entry.model, colorScheme: .light),
                appearance: .aqua,
                to: outputDir.appendingPathComponent("\(entry.slug).png")
            )
        }

        // 27: Dark appearance check for primary live receiving state
        try renderPNG(
            MenuBarStatePreviewFrame(model: ReceiverStateCatalog.receivingLive, colorScheme: .dark),
            appearance: .darkAqua,
            to: outputDir.appendingPathComponent("27-receiving-live-dark.png")
        )

        // 28: Standalone microphone permission explanation sheet
        try renderPNG(
            SheetPreviewFrame(colorScheme: .light) {
                MicrophonePermissionView()
            },
            appearance: .aqua,
            to: outputDir.appendingPathComponent("28-permission-sheet.png")
        )

        // 29..32: Pairing sheets (active, replacing device + copied, expired, unavailable)
        try renderPNG(
            SheetPreviewFrame(colorScheme: .light) {
                PairingSheetView(model: ReceiverStateCatalog.pairingActive)
            },
            appearance: .aqua,
            to: outputDir.appendingPathComponent("29-pairing-sheet-active.png")
        )

        try renderPNG(
            SheetPreviewFrame(colorScheme: .light) {
                PairingSheetView(model: ReceiverStateCatalog.pairingReplacingDevice)
            },
            appearance: .aqua,
            to: outputDir.appendingPathComponent("30-pairing-sheet-replacing.png")
        )

        try renderPNG(
            SheetPreviewFrame(colorScheme: .light) {
                PairingSheetView(model: ReceiverStateCatalog.pairingExpired)
            },
            appearance: .aqua,
            to: outputDir.appendingPathComponent("31-pairing-sheet-expired.png")
        )

        try renderPNG(
            SheetPreviewFrame(colorScheme: .light) {
                PairingSheetView(model: ReceiverStateCatalog.pairingUnavailable)
            },
            appearance: .aqua,
            to: outputDir.appendingPathComponent("32-pairing-sheet-unavailable.png")
        )

        try renderPNG(
            SheetPreviewFrame(colorScheme: .light) {
                PairingSheetView(model: ReceiverStateCatalog.pairingSucceeded)
            },
            appearance: .aqua,
            to: outputDir.appendingPathComponent("33-pairing-sheet-succeeded.png")
        )

        let files = try FileManager.default.contentsOfDirectory(atPath: outputDir.path)
            .filter { $0.hasSuffix(".png") }
            .sorted()
        XCTAssertEqual(files.count, 34)
    }

    @MainActor
    func testAboutSkyMicViewContainsRequiredCreditsAndRenders() throws {
        XCTAssertEqual(
            AboutSkyMicView.blackHoleCreditSentence,
            "The SkyMic audio driver is built from BlackHole by Existential Audio."
        )
        XCTAssertEqual(
            AboutSkyMicView.blackHoleURL.absoluteString,
            "https://github.com/ExistentialAudio/BlackHole"
        )
        XCTAssertEqual(
            AboutSkyMicView.existentialAudioDonateURL.absoluteString,
            "https://github.com/sponsors/ExistentialAudio"
        )
        XCTAssertEqual(
            AboutSkyMicView.sillURL.absoluteString,
            "https://github.com/Saffsanity/sill"
        )
        XCTAssertEqual(
            AboutSkyMicView.remoteMicrophoneURL.absoluteString,
            "https://github.com/wherexml/remote-microphone"
        )
        XCTAssertEqual(
            AboutSkyMicView.webRTCURL.absoluteString,
            "https://webrtc.org/"
        )
        XCTAssertTrue(AboutSkyMicView.deviceRenameSentence.contains("BlackHole's license"))
        XCTAssertTrue(AboutSkyMicView.upstreamPatchesSentence.contains("separate patches"))

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skymic-about-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try renderPNG(
            SheetPreviewFrame(colorScheme: .light) {
                AboutSkyMicView(appVersion: "0.1.0", buildNumber: "1", onClose: {})
            },
            appearance: .aqua,
            to: tempURL
        )
    }

    @MainActor
    func testMenuBarPopoverRendersWithAndWithoutUninstallItem() throws {
        let without = MenuBarPopoverView(
            model: ReceiverStateCatalog.waitingForDevice,
            actions: MacReceiverActions(onOpenAbout: {}, onUninstall: nil, onQuit: {})
        )
        let withUninstall = MenuBarPopoverView(
            model: ReceiverStateCatalog.waitingForDevice,
            actions: MacReceiverActions(onOpenAbout: {}, onUninstall: {}, onQuit: {})
        )
        XCTAssertFalse(without.showsUninstallMenuItem)
        XCTAssertTrue(withUninstall.showsUninstallMenuItem)

        let rWithout = ImageRenderer(content: without.environment(\.usesOffscreenControlFallbacks, true))
        rWithout.scale = 2.0
        let rWith = ImageRenderer(content: withUninstall.environment(\.usesOffscreenControlFallbacks, true))
        rWith.scale = 2.0
        let imgWithout = try XCTUnwrap(rWithout.cgImage)
        let imgWith = try XCTUnwrap(rWith.cgImage)
        XCTAssertGreaterThan(imgWith.height, imgWithout.height, "Popover with Uninstall item must render taller than without")
    }

    @MainActor
    func testRenderPausedAndMutedMenuSnapshot() throws {
        let outputDir: URL
        let keepOutput: Bool
        if let configured = ProcessInfo.processInfo.environment["SKYMIC_R04C_SHOTS_DIR"],
           !configured.isEmpty
        {
            outputDir = URL(fileURLWithPath: configured, isDirectory: true)
            keepOutput = true
        } else {
            outputDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("skymic-r04c-menu-\(UUID().uuidString)", isDirectory: true)
            keepOutput = false
        }
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer {
            if !keepOutput {
                try? FileManager.default.removeItem(at: outputDir)
            }
        }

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
        XCTAssertFalse(pausedMutedModel.muteControl.canToggle)
        try renderPNG(
            MenuBarStatePreviewFrame(model: pausedMutedModel, colorScheme: .light),
            appearance: .aqua,
            to: outputDir.appendingPathComponent("mac-menu-paused-muted.png")
        )
    }

    @MainActor
    private func renderPNG<V: View>(
        _ view: V,
        appearance name: NSAppearance.Name,
        to url: URL
    ) throws {
        var cgImage: CGImage?
        let renderBlock = {
            let renderer = ImageRenderer(
                content: view.environment(\.usesOffscreenControlFallbacks, true)
            )
            renderer.scale = 2.0
            cgImage = renderer.cgImage
        }

        if let appearance = NSAppearance(named: name) {
            appearance.performAsCurrentDrawingAppearance {
                renderBlock()
            }
        } else {
            renderBlock()
        }

        let image = try XCTUnwrap(cgImage, "ImageRenderer returned nil CGImage for \(url.lastPathComponent)")
        XCTAssertGreaterThan(image.width, 100, "Unexpectedly narrow image for \(url.lastPathComponent)")
        XCTAssertGreaterThan(image.height, 100, "Unexpectedly short image for \(url.lastPathComponent)")

        let rep = NSBitmapImageRep(cgImage: image)
        let pngData = try XCTUnwrap(
            rep.representation(using: .png, properties: [:]),
            "Failed to encode PNG for \(url.lastPathComponent)"
        )
        XCTAssertGreaterThan(pngData.count, 1_000, "PNG unexpectedly tiny for \(url.lastPathComponent)")
        try pngData.write(to: url, options: .atomic)
    }
}
