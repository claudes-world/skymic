// SPDX-License-Identifier: MIT

import Foundation
@testable import MicLinkCore
import XCTest
@testable import MicLinkPreview

final class SenderModelAndPairingTests: XCTestCase {

    // MARK: - SenderMachine Sending Indicator Rule

    func testSendingIndicatorRequiresEverySenderMachineCondition() {
        let base = SenderStateCatalog.connectedSending
        XCTAssertTrue(base.isSending)
        XCTAssertEqual(base.sendingIndicator.value, "Sending")
        XCTAssertEqual(base.sendingIndicator.tone, .live)

        // 1. Not wanted -> false
        let stopped = iPadSenderModel(
            pairedMac: base.pairedMac,
            wanted: false,
            capture: .running,
            connectionPhase: .stopped,
            activeLink: base.activeLink
        )
        XCTAssertFalse(stopped.isSending)

        // 2. Capture not running (including recovering) -> false
        for nonRunning: CaptureState in [
            .off, .starting, .recovering, .interrupted("Phone call"),
            .noInputAvailable, .microphoneCoveredOrMuted("Cover closed"),
            .needsForeground, .permissionDenied, .needsUserStart, .hardwareFailure("err"),
        ] {
            let model = iPadSenderModel(
                pairedMac: base.pairedMac,
                wanted: true,
                everConnected: true,
                capture: nonRunning,
                connectionPhase: .connected,
                activeLink: base.activeLink
            )
            XCTAssertFalse(model.isSending, "isSending must be false for capture state \(nonRunning)")
        }

        // 3. Muted -> false
        XCTAssertFalse(SenderStateCatalog.connectedMuted.isSending)
        XCTAssertEqual(SenderStateCatalog.connectedMuted.sendingIndicator.value, "Muted")

        // 4. Boundary not verified (committed/ice/dtls/boundaryMatches) -> false
        let boundaryVariants: [ActiveLinkSnapshot] = [
            ActiveLinkSnapshot(committed: false, iceConnected: true, dtlsConnected: true, boundaryMatches: true, selectedByMac: true, macOutputAvailable: true, healthy: true, lastAudioReportAgeMs: 200),
            ActiveLinkSnapshot(committed: true, iceConnected: false, dtlsConnected: true, boundaryMatches: true, selectedByMac: true, macOutputAvailable: true, healthy: true, lastAudioReportAgeMs: 200),
            ActiveLinkSnapshot(committed: true, iceConnected: true, dtlsConnected: false, boundaryMatches: true, selectedByMac: true, macOutputAvailable: true, healthy: true, lastAudioReportAgeMs: 200),
            ActiveLinkSnapshot(committed: true, iceConnected: true, dtlsConnected: true, boundaryMatches: false, selectedByMac: true, macOutputAvailable: true, healthy: true, lastAudioReportAgeMs: 200),
        ]
        for link in boundaryVariants {
            let model = iPadSenderModel(
                pairedMac: base.pairedMac,
                wanted: true,
                everConnected: true,
                capture: .running,
                connectionPhase: .connected,
                activeLink: link
            )
            XCTAssertFalse(model.isSending)
        }

        // 5. Not selected by Mac -> false
        let unselected = iPadSenderModel(
            pairedMac: base.pairedMac,
            wanted: true,
            everConnected: true,
            capture: .running,
            connectionPhase: .connected,
            activeLink: ActiveLinkSnapshot(
                committed: true, iceConnected: true, dtlsConnected: true, boundaryMatches: true,
                selectedByMac: false, macOutputAvailable: true, healthy: true, lastAudioReportAgeMs: 200
            )
        )
        XCTAssertFalse(unselected.isSending)

        // 6. Mac output unavailable -> false, and all iPad copy uses neutral wording (never hardcoding BlackHole 2ch)
        XCTAssertFalse(SenderStateCatalog.connectedMacOutputUnavailable.isSending)
        XCTAssertEqual(SenderStateCatalog.connectedMacOutputUnavailable.macOutputIndicator.value, "Unavailable")
        XCTAssertEqual(SenderStateCatalog.connectedMacOutputUnavailable.sendingIndicator.value, "No Mac Output")
        XCTAssertEqual(SenderStateCatalog.connectedSending.macOutputIndicator.value, "Ready")
        XCTAssertFalse(SenderStateCatalog.connectedSending.primaryStatusSubtitle.localizedCaseInsensitiveContains("blackhole"))
        XCTAssertFalse(SenderStateCatalog.connectedMacOutputUnavailable.primaryStatusSubtitle.localizedCaseInsensitiveContains("blackhole"))
        XCTAssertFalse(SenderStateCatalog.connectedMacOutputUnavailable.guidanceBanner?.title.localizedCaseInsensitiveContains("blackhole") ?? true)
        XCTAssertFalse(SenderStateCatalog.connectedMacOutputUnavailable.guidanceBanner?.message.localizedCaseInsensitiveContains("blackhole") ?? true)

        // 7. Audio report freshness boundary: 1500 ms -> true; 1501 ms -> false; nil -> false
        let exactBoundary = iPadSenderModel(
            pairedMac: base.pairedMac,
            wanted: true,
            everConnected: true,
            capture: .running,
            connectionPhase: .connected,
            activeLink: ActiveLinkSnapshot(
                committed: true, iceConnected: true, dtlsConnected: true, boundaryMatches: true,
                selectedByMac: true, macOutputAvailable: true, healthy: true, lastAudioReportAgeMs: 1_500
            )
        )
        XCTAssertTrue(exactBoundary.isSending)

        let staleAudio = iPadSenderModel(
            pairedMac: base.pairedMac,
            wanted: true,
            everConnected: true,
            capture: .running,
            connectionPhase: .connected,
            activeLink: ActiveLinkSnapshot(
                committed: true, iceConnected: true, dtlsConnected: true, boundaryMatches: true,
                selectedByMac: true, macOutputAvailable: true, healthy: true, lastAudioReportAgeMs: 1_501
            )
        )
        XCTAssertFalse(staleAudio.isSending)
        XCTAssertEqual(staleAudio.connectionIndicator.value, "Connected")
        XCTAssertEqual(staleAudio.sendingIndicator.value, "Waiting for Mac")

        let noAudioYet = iPadSenderModel(
            pairedMac: base.pairedMac,
            wanted: true,
            everConnected: true,
            capture: .running,
            connectionPhase: .connected,
            activeLink: ActiveLinkSnapshot(
                committed: true, iceConnected: true, dtlsConnected: true, boundaryMatches: true,
                selectedByMac: true, macOutputAvailable: true, healthy: true, lastAudioReportAgeMs: nil
            )
        )
        XCTAssertFalse(noAudioYet.isSending)
    }

    func testMachineStateMappingClearsTelemetryOnStopAndPreservesSendingFreshness() {
        var idle = MachineState()
        idle.wanted = false
        idle.foreground = true
        let mappedIdle = iPadSenderModel.from(
            machineState: idle,
            pairedMac: SenderStateCatalog.pairedMac,
            inputLevelDBFS: -12.0,
            networkQuality: SenderStateCatalog.goodNetwork,
            settings: CaptureSettings(),
            nowMs: 5_000
        )
        XCTAssertEqual(mappedIdle.connectionPhase, .stopped)
        XCTAssertEqual(mappedIdle.networkQuality, .empty)
        XCTAssertNil(mappedIdle.inputLevelDBFS)
        XCTAssertFalse(mappedIdle.isSending)

        let boundary = LinkBoundary(local: "100.100.42.19", remote: "100.100.42.8", index: 7)
        var live = MachineState()
        live.wanted = true
        live.foreground = true
        live.everConnected = true
        live.capture = .running
        live.active = Slot(
            id: UUID(),
            session: UUID(),
            revision: SenderStateCatalog.pairedMacRevision,
            peer: DeviceID(bytes: Array(repeating: 0x42, count: 16))!,
            phase: .receiving,
            boundary: boundary,
            selected: boundary,
            ice: true,
            dtls: true,
            channel: true,
            committed: true,
            monitoring: true,
            muted: false,
            chosen: true,
            output: true,
            healthy: true,
            rx: 50,
            lastAudio: 10_000,
            lastReport: 10_000
        )

        let fresh = iPadSenderModel.from(
            machineState: live,
            pairedMac: SenderStateCatalog.pairedMac,
            inputLevelDBFS: -16.0,
            networkQuality: SenderStateCatalog.goodNetwork,
            settings: CaptureSettings(),
            nowMs: 11_500
        )
        XCTAssertEqual(fresh.connectionPhase, .connected)
        XCTAssertTrue(fresh.isSending)

        // At 11_501 ms (1501 ms after lastAudio, still inside 3000 ms watchdog): Connected, NOT Sending.
        let stale = iPadSenderModel.from(
            machineState: live,
            pairedMac: SenderStateCatalog.pairedMac,
            inputLevelDBFS: -16.0,
            networkQuality: SenderStateCatalog.goodNetwork,
            settings: CaptureSettings(),
            nowMs: 11_501
        )
        XCTAssertEqual(stale.connectionPhase, .connected)
        XCTAssertFalse(stale.isSending)

        // Capture recovering is treated as a known pause: link stays connected, sending is false.
        var recovering = live
        recovering.capture = .recovering
        let mappedRecovering = iPadSenderModel.from(
            machineState: recovering,
            pairedMac: SenderStateCatalog.pairedMac,
            inputLevelDBFS: -16.0,
            networkQuality: SenderStateCatalog.goodNetwork,
            settings: CaptureSettings(),
            nowMs: 10_500
        )
        XCTAssertTrue(mappedRecovering.isCaptureKnownPause)
        XCTAssertEqual(mappedRecovering.connectionPhase, .connected)
        XCTAssertEqual(mappedRecovering.microphoneIndicator.value, "Recovering")
        XCTAssertFalse(mappedRecovering.isSending)
        XCTAssertNotNil(mappedRecovering.guidanceBanner)
    }

    // MARK: - Complete State, Capture, Recovery, and Halt Coverage

    func testCatalogCoversAllCaptureStatesRecoveryReasonsAndHaltReasons() {
        let senderModels = SenderStateCatalog.allSenderStates.map(\.model)

        // Every CaptureState family including recovering
        XCTAssertTrue(senderModels.contains { $0.capture == .off })
        XCTAssertTrue(senderModels.contains { $0.capture == .starting })
        XCTAssertTrue(senderModels.contains { $0.capture == .recovering })
        XCTAssertTrue(senderModels.contains { $0.capture == .running })
        XCTAssertTrue(senderModels.contains { if case .interrupted = $0.capture { return true }; return false })
        XCTAssertTrue(senderModels.contains { $0.capture == .noInputAvailable })
        XCTAssertTrue(senderModels.contains { if case .microphoneCoveredOrMuted = $0.capture { return true }; return false })
        XCTAssertTrue(senderModels.contains { $0.capture == .needsForeground })
        XCTAssertTrue(senderModels.contains { $0.capture == .permissionDenied })
        XCTAssertTrue(senderModels.contains { $0.capture == .needsUserStart })
        XCTAssertTrue(senderModels.contains { if case .hardwareFailure = $0.capture { return true }; return false })

        // Every RecoveryReason
        let allRecoveryReasons: [RecoveryReason] = [
            .audioStalled, .reportsStalled, .connectionDropped, .udpMayBeRestricted,
            .macBusy, .noTailscalePath, .versionMismatch, .macInternalError,
            .notRecognisedRetrying, .pairingRevoked, .remoteBoundaryMismatch,
        ]
        for reason in allRecoveryReasons {
            XCTAssertTrue(
                senderModels.contains { $0.recoveryReason == reason },
                "Missing catalog state for RecoveryReason.\(reason)"
            )
            let banner = reason.banner(macName: "Mac Studio")
            XCTAssertFalse(banner.title.isEmpty)
            XCTAssertFalse(banner.message.isEmpty)
        }

        // Every HaltReason
        let haltCatalogReasons = senderModels.compactMap(\.haltReason)
        XCTAssertTrue(haltCatalogReasons.contains(.permissionDenied))
        XCTAssertTrue(haltCatalogReasons.contains(.audioServicesReset))
        XCTAssertTrue(haltCatalogReasons.contains { if case .hardwareFailure = $0 { return true }; return false })
        XCTAssertTrue(haltCatalogReasons.contains(.unexpectedMicrophoneStop))
        XCTAssertTrue(haltCatalogReasons.contains { if case .microphoneStartFailed = $0 { return true }; return false })
        XCTAssertTrue(haltCatalogReasons.contains(.pairingRevoked))
        XCTAssertTrue(haltCatalogReasons.contains(.notRecognisedRepeated))
        XCTAssertTrue(haltCatalogReasons.contains(.localBoundaryViolation))
        XCTAssertTrue(haltCatalogReasons.contains(.pairingRemoved))
        XCTAssertTrue(haltCatalogReasons.contains { if case .pairingChanged = $0 { return true }; return false })
        XCTAssertTrue(haltCatalogReasons.contains(.foregroundRequired))
        XCTAssertTrue(haltCatalogReasons.contains(.pairingRequired))

        // Verify `.waitingForPermission` and `.waitingForActivation`
        // derivation from MachineState and all 4 exhaustive `connectionPhase` projections.
        var permState = MachineState()
        permState.wanted = true
        permState.foreground = true
        permState.permission = .pending
        permState.captureStarted = false
        let permModel = iPadSenderModel.from(
            machineState: permState,
            pairedMac: SenderStateCatalog.pairedMac,
            inputLevelDBFS: nil,
            networkQuality: .empty,
            settings: CaptureSettings(),
            nowMs: 1_000
        )
        XCTAssertEqual(permModel.connectionPhase, .waitingForPermission)
        XCTAssertEqual(permModel.connectionIndicator.value, "Waiting for Permission")
        XCTAssertEqual(permModel.primaryStatusTitle, "Waiting for Microphone Permission")
        XCTAssertEqual(permModel.primaryStatusBadge, "Permission")
        XCTAssertTrue(permModel.primaryStatusSubtitle.contains("Allow microphone access"))

        var actState = MachineState()
        actState.wanted = true
        actState.foreground = false
        actState.permission = .granted
        actState.captureStarted = false
        let actModel = iPadSenderModel.from(
            machineState: actState,
            pairedMac: SenderStateCatalog.pairedMac,
            inputLevelDBFS: nil,
            networkQuality: .empty,
            settings: CaptureSettings(),
            nowMs: 1_000
        )
        XCTAssertEqual(actModel.connectionPhase, .waitingForActivation)
        XCTAssertEqual(actModel.connectionIndicator.value, "Open SkyMic")
        XCTAssertEqual(actModel.primaryStatusTitle, "Open SkyMic to Start")
        XCTAssertEqual(actModel.primaryStatusBadge, "Open App")
        XCTAssertTrue(actModel.primaryStatusSubtitle.contains("Return to SkyMic"))

        // Distinct revocation banner vs repeated refusal banner
        let revokedHalt = SenderStateCatalog.haltPairingRevoked
        XCTAssertNotNil(revokedHalt.pairedMac)
        XCTAssertTrue(revokedHalt.guidanceBanner?.message.contains("revoked pairing") ?? false)
        XCTAssertNotEqual(revokedHalt.guidanceBanner?.message, SenderStateCatalog.haltNotRecognisedRepeated.guidanceBanner?.message)

        // Repeated refusal halt wording + preserved pairing
        let refusalHalt = SenderStateCatalog.haltNotRecognisedRepeated
        XCTAssertNotNil(refusalHalt.pairedMac, "Refusal halt must never erase the paired Mac")
        XCTAssertTrue(refusalHalt.canStart, "User must be able to tap Start to retry after refusal halt")
        XCTAssertTrue(
            refusalHalt.guidanceBanner?.message.contains("Pair again or tap Start to retry") ?? false
        )
    }

    // MARK: - Pairing Parsing, Validation, Confirmation, and Results

    func testPairingTypedAndWholeLinePasteValidation() throws {
        // Whole line with explicit port
        let pastedExplicit = try PairingFlowModel.parseWholeLine("100.100.42.8:47611 7K4M-9P2Q-XW3N").get()
        XCTAssertEqual(pastedExplicit.endpoint.canonicalString, "100.100.42.8:47611")
        XCTAssertEqual(pastedExplicit.code.formatted, "7K4M-9P2Q-XW3N")
        XCTAssertFalse(pastedExplicit.usedDefaultPort)

        // Whole line omitting port defaults to 47611
        let pastedDefaultPort = try PairingFlowModel.parseWholeLine("100.100.42.8 7k4m 9p2q xw3n").get()
        XCTAssertEqual(pastedDefaultPort.endpoint.canonicalString, "100.100.42.8:47611")
        XCTAssertEqual(pastedDefaultPort.code.formatted, "7K4M-9P2Q-XW3N")
        XCTAssertTrue(pastedDefaultPort.usedDefaultPort)

        // Typed address without port + Crockford normalization (O->0, I/L->1)
        let typed = try PairingFlowModel.validateTyped(address: "100.64.0.9", code: "o-i-l-0 1234 abcd").get()
        XCTAssertEqual(typed.endpoint.canonicalString, "100.64.0.9:47611")
        XCTAssertEqual(typed.code.formatted, "0110-1234-ABCD")
        XCTAssertTrue(typed.usedDefaultPort)

        // Redaction: code must never appear in description
        XCTAssertFalse(typed.description.contains("0110"))
        XCTAssertFalse(SenderStateCatalog.pairingEntryFilled.description.contains("7K4M"))

        // Rejects non-tailnet, bad port, invalid character U, and non-ASCII before folding
        XCTAssertEqual(
            PairingFlowModel.validateTyped(address: "192.168.1.5", code: "7K4M-9P2Q-XW3N"),
            .failure(.notTailnetAddress)
        )
        XCTAssertEqual(
            PairingFlowModel.validateTyped(address: "100.100.42.8:65536", code: "7K4M-9P2Q-XW3N"),
            .failure(.invalidPort)
        )
        XCTAssertEqual(
            PairingFlowModel.validateTyped(address: "100.100.42.8", code: "7K4M-9P2Q-XW3U"),
            .failure(.invalidCodeCharacter)
        )
        XCTAssertEqual(
            PairingFlowModel.validateTyped(address: "100.100.42.8", code: "7K4M-9P2Q-XW3\u{0131}"),
            .failure(.nonASCII)
        )
        XCTAssertEqual(
            PairingFlowModel.parseWholeLine("100.100.42.8:47611\u{00A0}7K4M-9P2Q-XW3N"),
            .failure(.nonASCII)
        )
    }

    func testPairingFailuresMapToClearResultsAndCatalogCoversAllSixRequiredResults() {
        let ep = SenderStateCatalog.defaultEndpointString
        XCTAssertEqual(PairingResult.from(failure: .rejected(.failed), endpoint: ep), .wrongCode)
        XCTAssertEqual(PairingResult.from(failure: .badTag, endpoint: ep), .wrongCode)
        XCTAssertEqual(PairingResult.from(failure: .rejected(.expiredOrNoCode), endpoint: ep), .codeExpired)
        XCTAssertEqual(PairingResult.from(failure: .expired, endpoint: ep), .codeExpired)
        XCTAssertEqual(PairingResult.from(failure: .rejected(.busy), endpoint: ep), .macBusy)
        XCTAssertEqual(PairingResult.from(failure: .timeout, endpoint: ep), .macNotReachable(endpoint: ep))
        XCTAssertEqual(PairingResult.from(failure: .storageFailed, endpoint: ep), .storageFailed)

        let pairingSteps = SenderStateCatalog.allPairingStates.map(\.model.step)
        XCTAssertTrue(pairingSteps.contains { if case .confirmingDestination = $0 { return true }; return false })
        XCTAssertTrue(pairingSteps.contains(.result(.paired(macName: "Mac Studio", endpoint: ep))))
        XCTAssertTrue(pairingSteps.contains(.result(.pairedPendingMacConfirmation(macName: "Mac Studio", endpoint: ep))))
        XCTAssertTrue(pairingSteps.contains(.result(.wrongCode)))
        XCTAssertTrue(pairingSteps.contains(.result(.codeExpired)))
        XCTAssertTrue(pairingSteps.contains(.result(.macBusy)))
        XCTAssertTrue(pairingSteps.contains(.result(.macNotReachable(endpoint: ep))))
    }

    func testProductCopyContainsNoPlaceholderOrInternalWords() {
        let forbidden = ["demo", "mock", "test", "unverified"]
        var texts: [String] = []

        for entry in SenderStateCatalog.allSenderStates {
            let m = entry.model
            texts.append(m.primaryStatusTitle)
            texts.append(m.primaryStatusBadge)
            texts.append(m.primaryStatusSubtitle)
            texts.append(m.inputLevelReadout)
            texts.append(m.microphoneIndicator.value)
            texts.append(m.connectionIndicator.value)
            texts.append(m.sendingIndicator.value)
            texts.append(m.macOutputIndicator.value)
            texts.append(m.networkQualityIndicator.value)
            if let banner = m.guidanceBanner {
                texts.append(banner.title)
                texts.append(banner.message)
                if let action = banner.action {
                    texts.append(action.buttonTitle)
                }
            }
        }

        for entry in SenderStateCatalog.allPairingStates {
            switch entry.model.step {
            case .entry(_, _, let err, let notice):
                if let err { texts.append(err.message) }
                if let notice { texts.append(notice) }
            case .result(let res):
                texts.append(res.title)
                texts.append(res.message)
                texts.append(res.primaryActionTitle)
            case .confirmingDestination, .connecting:
                break
            }
        }

        for text in texts {
            let lower = text.lowercased()
            for word in forbidden {
                let pattern = "\\b\(word)\\b"
                XCTAssertNil(
                    lower.range(of: pattern, options: .regularExpression),
                    "Forbidden wording '\(word)' appeared in UI text: \(text)"
                )
            }
        }
    }

    @MainActor
    func testMuteButtonPressTrackerCapturesTargetAtPressBeginAcrossRemoteFlip() {
        let tracker = MuteButtonPressTracker()
        let muteReq = MuteButtonRequest(targetMuted: true, captureEpoch: 1, muteOrder: 1, wasRunning: true)
        let unmuteReq = MuteButtonRequest(targetMuted: false, captureEpoch: 1, muteOrder: 2, wasRunning: true)
        // Button shows "Mute" (targetMuted = true) when press begins.
        tracker.beginPress(renderedRequest: muteReq)
        // Before release, remote mute flips model.muted to true and advances muteOrder to 2.
        let released = tracker.activate(renderedRequest: unmuteReq)
        XCTAssertEqual(released, muteReq, "Press begun on 'Mute' must still commit exact press-begin request, never unmute")

        // VoiceOver / keyboard activation without touch-down uses current rendered request.
        XCTAssertEqual(tracker.activate(renderedRequest: unmuteReq), unmuteReq)
        XCTAssertEqual(tracker.activate(renderedRequest: muteReq), muteReq)
    }

    @MainActor
    func testAppMuteButtonEligibilityAndDisabledReasons() {
        let tracker = MuteButtonPressTracker()

        // 1. Stopped + muted -> Unmute stays enabled (deliberate unmute while stopped).
        let stoppedMuted = iPadSenderModel(
            pairedMac: SenderStateCatalog.pairedMac,
            wanted: false,
            muted: true,
            capture: .off,
            connectionPhase: .stopped
        )
        let stoppedBinding = LinkedSenderView.makeMuteButtonBinding(model: stoppedMuted, tracker: tracker, onSetMute: { _ in })
        XCTAssertTrue(stoppedBinding.isEnabled)
        XCTAssertNil(stoppedBinding.disabledReason)
        XCTAssertEqual(stoppedBinding.title, "Unmute")

        // 2. Running + paused + muted -> Unmute disabled with visible plain reason.
        let pausedMuted = iPadSenderModel(
            pairedMac: SenderStateCatalog.pairedMac,
            wanted: true,
            muted: true,
            everConnected: true,
            capture: .interrupted(""),
            connectionPhase: .connected,
            activeLink: SenderStateCatalog.healthyLink
        )
        let pausedBinding = LinkedSenderView.makeMuteButtonBinding(model: pausedMuted, tracker: tracker, onSetMute: { _ in })
        XCTAssertFalse(pausedBinding.isEnabled)
        XCTAssertEqual(pausedBinding.disabledReason, "Microphone is paused")
        XCTAssertFalse(pausedBinding.disabledReason?.localizedCaseInsensitiveContains("siri") ?? false)
        XCTAssertEqual(pausedBinding.title, "Unmute")

        // 3. External interruption while capture == .running + muted -> Unmute disabled with reason.
        let extIntMuted = iPadSenderModel(
            pairedMac: SenderStateCatalog.pairedMac,
            wanted: true,
            muted: true,
            isAudioInterrupted: true,
            everConnected: true,
            capture: .running,
            connectionPhase: .connected,
            activeLink: SenderStateCatalog.healthyLink
        )
        let extBinding = LinkedSenderView.makeMuteButtonBinding(model: extIntMuted, tracker: tracker, onSetMute: { _ in })
        XCTAssertFalse(extBinding.isEnabled)
        XCTAssertEqual(extBinding.disabledReason, "Microphone is paused by an interruption")

        // 4. Running + paused + unmuted -> Mute stays unconditional.
        let pausedUnmuted = SenderStateCatalog.captureInterrupted
        let muteBinding = LinkedSenderView.makeMuteButtonBinding(model: pausedUnmuted, tracker: tracker, onSetMute: { _ in })
        XCTAssertTrue(muteBinding.isEnabled)
        XCTAssertNil(muteBinding.disabledReason)
        XCTAssertEqual(muteBinding.title, "Mute")

        // 5. Running + capture running + not interrupted + muted -> Unmute enabled.
        let liveMutedBinding = LinkedSenderView.makeMuteButtonBinding(model: SenderStateCatalog.connectedMuted, tracker: tracker, onSetMute: { _ in })
        XCTAssertTrue(liveMutedBinding.isEnabled)
        XCTAssertNil(liveMutedBinding.disabledReason)
    }
}
