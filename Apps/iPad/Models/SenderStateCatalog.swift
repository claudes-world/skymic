// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

/// Catalog of iPad sender states, capture states, recovery causes, halt reasons,
/// and pairing steps/results for visual inspection and state verification.
public enum SenderStateCatalog: Sendable {
    public static let defaultAddress = "100.100.42.8"
    public static let defaultPort: UInt16 = Timing.defaultPort
    public static let defaultEndpointString = "\(defaultAddress):\(defaultPort)"
    public static let defaultEndpoint = try! PairingEndpoint(host: defaultAddress, port: defaultPort)
    public static let primaryPairingCode = "7K4M-9P2Q-XW3N"
    public static let pasteLine = "\(defaultEndpointString) \(primaryPairingCode)"

    public static let pairedMacRevision = UUID(uuidString: "C8F2B910-4D31-4E9B-8A16-2F7D3E19C402")!

    public static let pairedMac = PairedMacSummary(
        revision: pairedMacRevision,
        name: "Mac Studio",
        endpoint: defaultEndpointString,
        pendingMacConfirmation: false
    )

    public static let pairedMacPendingConfirmation = PairedMacSummary(
        revision: pairedMacRevision,
        name: "Mac Studio",
        endpoint: defaultEndpointString,
        pendingMacConfirmation: true
    )

    public static let healthyLink = ActiveLinkSnapshot(
        committed: true,
        iceConnected: true,
        dtlsConnected: true,
        boundaryMatches: true,
        selectedByMac: true,
        macOutputAvailable: true,
        healthy: true,
        hasHealthReport: true,
        lastAudioReportAgeMs: 420
    )

    public static let goodNetwork = NetworkQualityMetrics(
        roundTripMs: 28.0,
        packetLossPercent: 0.0
    )

    public static let impairedNetwork = NetworkQualityMetrics(
        roundTripMs: 248.0,
        packetLossPercent: 4.8
    )

    public static let degradedNetwork = NetworkQualityMetrics(
        roundTripMs: 312.0,
        packetLossPercent: 11.4
    )

    // MARK: - Core Sender States

    public static let unpaired = iPadSenderModel(
        pairedMac: nil,
        wanted: false,
        capture: .off,
        connectionPhase: .unpaired
    )

    public static let stoppedReady = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .off,
        connectionPhase: .stopped
    )

    public static let stoppedPendingMacConfirmation = iPadSenderModel(
        pairedMac: pairedMacPendingConfirmation,
        wanted: false,
        capture: .off,
        connectionPhase: .stopped
    )

    public static let startingMicrophone = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        capture: .starting,
        connectionPhase: .waitingForMicrophone
    )

    public static let connecting = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: false,
        capture: .running,
        inputLevelDBFS: -24.0,
        connectionPhase: .connecting
    )

    public static let verifying = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: false,
        capture: .running,
        inputLevelDBFS: -22.0,
        connectionPhase: .verifying,
        networkQuality: NetworkQualityMetrics(roundTripMs: 31.0, packetLossPercent: nil)
    )

    public static let connectedSending = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -18.0,
        connectionPhase: .connected,
        activeLink: healthyLink,
        networkQuality: goodNetwork
    )

    public static let connectedImpairedNetwork = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -21.0,
        connectionPhase: .connected,
        activeLink: healthyLink,
        networkQuality: impairedNetwork
    )

    public static let connectedMuted = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        muted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -19.0,
        connectionPhase: .connected,
        activeLink: healthyLink,
        networkQuality: goodNetwork
    )

    /// Connected incumbent whose Mac has not yet reported new audio within 1.5 s (within 3 s watchdog).
    /// Demonstrates `SenderMachine`'s rule: Connection is Connected, Sending is false.
    public static let connectedAwaitingAudioReport = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -20.0,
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
            lastAudioReportAgeMs: 2_100
        ),
        networkQuality: impairedNetwork
    )

    public static let connectedMacOutputUnavailable = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -18.0,
        connectionPhase: .connected,
        activeLink: ActiveLinkSnapshot(
            committed: true,
            iceConnected: true,
            dtlsConnected: true,
            boundaryMatches: true,
            selectedByMac: true,
            macOutputAvailable: false,
            healthy: true,
            hasHealthReport: true,
            lastAudioReportAgeMs: 400
        ),
        networkQuality: goodNetwork
    )

    public static let connectedRecheckingBoundary = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -22.0,
        connectionPhase: .recheckingBoundary,
        activeLink: ActiveLinkSnapshot(
            committed: true,
            iceConnected: true,
            dtlsConnected: true,
            boundaryMatches: false,
            selectedByMac: true,
            macOutputAvailable: true,
            healthy: false,
            hasHealthReport: true,
            lastAudioReportAgeMs: 650
        ),
        networkQuality: goodNetwork
    )

    // MARK: - Known-Pause Capture States (Including `recovering`)

    public static let captureRecovering = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .recovering,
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
        networkQuality: goodNetwork
    )

    public static let captureInterrupted = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .interrupted("a phone call"),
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
        networkQuality: goodNetwork
    )

    public static let captureNoInput = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .noInputAvailable,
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
        networkQuality: goodNetwork
    )

    public static let captureCoveredOrMuted = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .microphoneCoveredOrMuted("Smart Folio cover is closed"),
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
        networkQuality: goodNetwork
    )

    public static let captureNeedsForeground = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        foreground: false,
        everConnected: true,
        capture: .needsForeground,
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
        networkQuality: goodNetwork
    )

    // MARK: - Recovery Reasons

    public static let recoveryAudioStalled = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -19.0,
        connectionPhase: .recovering,
        activeLink: ActiveLinkSnapshot(
            committed: true,
            iceConnected: true,
            dtlsConnected: true,
            boundaryMatches: true,
            selectedByMac: true,
            macOutputAvailable: true,
            healthy: false,
            hasHealthReport: true,
            lastAudioReportAgeMs: 3_400
        ),
        recoveryReason: .audioStalled,
        networkQuality: degradedNetwork
    )

    public static let recoveryReportsStalled = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -20.0,
        connectionPhase: .recovering,
        activeLink: ActiveLinkSnapshot(
            committed: true,
            iceConnected: true,
            dtlsConnected: true,
            boundaryMatches: true,
            selectedByMac: true,
            macOutputAvailable: true,
            healthy: false,
            hasHealthReport: true,
            lastAudioReportAgeMs: 3_600
        ),
        recoveryReason: .reportsStalled,
        networkQuality: degradedNetwork
    )

    public static let recoveryConnectionDropped = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -22.0,
        connectionPhase: .recovering,
        recoveryReason: .connectionDropped
    )

    public static let recoveryUDPRestricted = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: false,
        capture: .running,
        inputLevelDBFS: -23.0,
        connectionPhase: .connecting,
        recoveryReason: .udpMayBeRestricted
    )

    public static let recoveryMacBusy = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: false,
        capture: .running,
        inputLevelDBFS: -21.0,
        connectionPhase: .connecting,
        recoveryReason: .macBusy
    )

    public static let recoveryNoTailscalePath = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -21.0,
        connectionPhase: .recovering,
        recoveryReason: .noTailscalePath
    )

    public static let recoveryVersionMismatch = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: false,
        capture: .running,
        inputLevelDBFS: -25.0,
        connectionPhase: .connecting,
        recoveryReason: .versionMismatch
    )

    public static let recoveryMacInternalError = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -20.0,
        connectionPhase: .recovering,
        recoveryReason: .macInternalError
    )

    public static let recoveryNotRecognisedRetrying = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: false,
        capture: .running,
        inputLevelDBFS: -22.0,
        connectionPhase: .connecting,
        recoveryReason: .notRecognisedRetrying
    )

    public static let recoveryPairingRevoked = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -22.0,
        connectionPhase: .recovering,
        recoveryReason: .pairingRevoked
    )

    public static let recoveryRemoteBoundaryMismatch = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        everConnected: true,
        capture: .running,
        inputLevelDBFS: -20.0,
        connectionPhase: .recovering,
        recoveryReason: .remoteBoundaryMismatch
    )

    // MARK: - Halt Reasons, Prerequisites & Store Error

    public static let haltPermissionDenied = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .permissionDenied,
        connectionPhase: .stopped,
        haltReason: .permissionDenied
    )

    public static let haltAudioServicesReset = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .needsUserStart,
        connectionPhase: .stopped,
        haltReason: .audioServicesReset
    )

    public static let waitingForPermission = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        foreground: true,
        capture: .off,
        connectionPhase: .waitingForPermission
    )

    public static let waitingForActivation = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: true,
        foreground: false,
        capture: .off,
        connectionPhase: .waitingForActivation
    )

    public static let haltHardwareFailure = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .hardwareFailure(CaptureFailure(category: .hardwareError).displayText),
        connectionPhase: .stopped,
        haltReason: .hardwareFailure(CaptureFailure(category: .hardwareError))
    )

    public static let haltUnexpectedMicStop = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .off,
        connectionPhase: .stopped,
        haltReason: .unexpectedMicrophoneStop
    )

    public static let haltMicStartFailed = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .off,
        connectionPhase: .stopped,
        haltReason: .microphoneStartFailed(CaptureFailure(category: .startFailed))
    )

    public static let haltPairingRevoked = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .off,
        connectionPhase: .stopped,
        haltReason: .pairingRevoked
    )

    public static let haltNotRecognisedRepeated = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .off,
        connectionPhase: .stopped,
        haltReason: .notRecognisedRepeated
    )

    public static let haltLocalBoundaryViolation = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .off,
        connectionPhase: .stopped,
        haltReason: .localBoundaryViolation
    )

    public static let haltPairingRemoved = iPadSenderModel(
        pairedMac: nil,
        wanted: false,
        capture: .off,
        connectionPhase: .unpaired,
        haltReason: .pairingRemoved
    )

    public static let haltPairingChanged = iPadSenderModel(
        pairedMac: PairedMacSummary(
            revision: UUID(uuidString: "7B4E6211-9F1A-4D7E-8C22-4E8120AA319F")!,
            name: "MacBook Pro",
            endpoint: "100.100.42.15:47611"
        ),
        wanted: false,
        capture: .off,
        connectionPhase: .stopped,
        haltReason: .pairingChanged(newMacName: "MacBook Pro")
    )

    public static let haltForegroundRequired = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        foreground: false,
        capture: .off,
        connectionPhase: .stopped,
        haltReason: .foregroundRequired
    )

    public static let haltPairingRequired = iPadSenderModel(
        pairedMac: nil,
        wanted: false,
        foreground: true,
        capture: .off,
        connectionPhase: .unpaired,
        haltReason: .pairingRequired
    )

    public static let noticeStoreError = iPadSenderModel(
        pairedMac: pairedMac,
        wanted: false,
        capture: .off,
        connectionPhase: .stopped,
        storeErrorMessage: "Keychain returned a storage error."
    )

    // MARK: - Pairing Flow States

    public static let pairingEntryEmpty = PairingFlowModel(
        step: .entry(addressText: "", codeText: ""),
        replacingMacName: nil
    )

    public static let pairingEntryFilled = PairingFlowModel(
        step: .entry(
            addressText: defaultEndpointString,
            codeText: primaryPairingCode,
            validationError: nil,
            pasteNotice: "Pasted address and code from clipboard."
        ),
        replacingMacName: nil
    )

    public static let pairingEntryValidationError = PairingFlowModel(
        step: .entry(
            addressText: "192.168.1.40:47611",
            codeText: primaryPairingCode,
            validationError: .notTailnetAddress,
            pasteNotice: nil
        ),
        replacingMacName: nil
    )

    public static let pairingConfirmAddress = PairingFlowModel(
        step: .confirmingDestination(
            endpoint: defaultEndpoint,
            usedDefaultPort: false
        ),
        replacingMacName: nil
    )

    public static let pairingConfirmReplacingDefaultPort = PairingFlowModel(
        step: .confirmingDestination(
            endpoint: defaultEndpoint,
            usedDefaultPort: true
        ),
        replacingMacName: pairedMac.name
    )

    public static let pairingConnecting = PairingFlowModel(
        step: .connecting(endpoint: defaultEndpoint),
        replacingMacName: nil
    )

    public static let pairingResultPaired = PairingFlowModel(
        step: .result(.paired(macName: pairedMac.name, endpoint: defaultEndpointString)),
        replacingMacName: nil
    )

    public static let pairingResultPendingMac = PairingFlowModel(
        step: .result(.pairedPendingMacConfirmation(macName: pairedMac.name, endpoint: defaultEndpointString)),
        replacingMacName: nil
    )

    public static let pairingResultWrongCode = PairingFlowModel(
        step: .result(.wrongCode),
        replacingMacName: nil
    )

    public static let pairingResultCodeExpired = PairingFlowModel(
        step: .result(.codeExpired),
        replacingMacName: nil
    )

    public static let pairingResultMacBusy = PairingFlowModel(
        step: .result(.macBusy),
        replacingMacName: nil
    )

    public static let pairingResultMacNotReachable = PairingFlowModel(
        step: .result(.macNotReachable(endpoint: defaultEndpointString)),
        replacingMacName: nil
    )

    // MARK: - Ordered Render Catalogs

    public struct NamedSenderState: Equatable, Sendable {
        public let slug: String
        public let model: iPadSenderModel

        public init(slug: String, model: iPadSenderModel) {
            self.slug = slug
            self.model = model
        }
    }

    public struct NamedPairingState: Equatable, Sendable {
        public let slug: String
        public let model: PairingFlowModel

        public init(slug: String, model: PairingFlowModel) {
            self.slug = slug
            self.model = model
        }
    }

    public static let allSenderStates: [NamedSenderState] = [
        NamedSenderState(slug: "01-unpaired", model: unpaired),
        NamedSenderState(slug: "02-stopped-ready", model: stoppedReady),
        NamedSenderState(slug: "03-stopped-pending-mac-confirmation", model: stoppedPendingMacConfirmation),
        NamedSenderState(slug: "03a-waiting-for-permission", model: waitingForPermission),
        NamedSenderState(slug: "03b-waiting-for-activation", model: waitingForActivation),
        NamedSenderState(slug: "04-starting-microphone", model: startingMicrophone),
        NamedSenderState(slug: "05-connecting", model: connecting),
        NamedSenderState(slug: "06-verifying", model: verifying),
        NamedSenderState(slug: "07-connected-sending", model: connectedSending),
        NamedSenderState(slug: "08-connected-impaired-network", model: connectedImpairedNetwork),
        NamedSenderState(slug: "09-connected-muted", model: connectedMuted),
        NamedSenderState(slug: "10-connected-awaiting-audio-report", model: connectedAwaitingAudioReport),
        NamedSenderState(slug: "11-connected-mac-output-unavailable", model: connectedMacOutputUnavailable),
        NamedSenderState(slug: "12-connected-rechecking-boundary", model: connectedRecheckingBoundary),
        NamedSenderState(slug: "13-capture-recovering", model: captureRecovering),
        NamedSenderState(slug: "14-capture-interrupted", model: captureInterrupted),
        NamedSenderState(slug: "15-capture-no-input", model: captureNoInput),
        NamedSenderState(slug: "16-capture-covered-or-muted", model: captureCoveredOrMuted),
        NamedSenderState(slug: "17-capture-needs-foreground", model: captureNeedsForeground),
        NamedSenderState(slug: "18-recovery-audio-stalled", model: recoveryAudioStalled),
        NamedSenderState(slug: "19-recovery-reports-stalled", model: recoveryReportsStalled),
        NamedSenderState(slug: "20-recovery-connection-dropped", model: recoveryConnectionDropped),
        NamedSenderState(slug: "21-recovery-udp-restricted", model: recoveryUDPRestricted),
        NamedSenderState(slug: "22-recovery-mac-busy", model: recoveryMacBusy),
        NamedSenderState(slug: "23-recovery-no-tailscale-path", model: recoveryNoTailscalePath),
        NamedSenderState(slug: "24-recovery-version-mismatch", model: recoveryVersionMismatch),
        NamedSenderState(slug: "25-recovery-mac-internal-error", model: recoveryMacInternalError),
        NamedSenderState(slug: "26-recovery-not-recognised-retrying", model: recoveryNotRecognisedRetrying),
        NamedSenderState(slug: "27-recovery-pairing-revoked", model: recoveryPairingRevoked),
        NamedSenderState(slug: "28-recovery-remote-boundary-mismatch", model: recoveryRemoteBoundaryMismatch),
        NamedSenderState(slug: "29-halt-permission-denied", model: haltPermissionDenied),
        NamedSenderState(slug: "30-halt-audio-services-reset", model: haltAudioServicesReset),
        NamedSenderState(slug: "31-halt-hardware-failure", model: haltHardwareFailure),
        NamedSenderState(slug: "32-halt-unexpected-mic-stop", model: haltUnexpectedMicStop),
        NamedSenderState(slug: "33-halt-mic-start-failed", model: haltMicStartFailed),
        NamedSenderState(slug: "33a-halt-pairing-revoked", model: haltPairingRevoked),
        NamedSenderState(slug: "34-halt-not-recognised-repeated", model: haltNotRecognisedRepeated),
        NamedSenderState(slug: "35-halt-local-boundary-violation", model: haltLocalBoundaryViolation),
        NamedSenderState(slug: "36-halt-pairing-removed", model: haltPairingRemoved),
        NamedSenderState(slug: "37-halt-pairing-changed", model: haltPairingChanged),
        NamedSenderState(slug: "38-halt-foreground-required", model: haltForegroundRequired),
        NamedSenderState(slug: "39-halt-pairing-required", model: haltPairingRequired),
        NamedSenderState(slug: "40-notice-store-error", model: noticeStoreError),
    ]

    public static let allPairingStates: [NamedPairingState] = [
        NamedPairingState(slug: "41-pairing-entry-empty", model: pairingEntryEmpty),
        NamedPairingState(slug: "42-pairing-entry-filled", model: pairingEntryFilled),
        NamedPairingState(slug: "43-pairing-entry-validation-error", model: pairingEntryValidationError),
        NamedPairingState(slug: "44-pairing-confirm-address", model: pairingConfirmAddress),
        NamedPairingState(slug: "45-pairing-confirm-replacing", model: pairingConfirmReplacingDefaultPort),
        NamedPairingState(slug: "46-pairing-connecting", model: pairingConnecting),
        NamedPairingState(slug: "47-pairing-result-paired", model: pairingResultPaired),
        NamedPairingState(slug: "48-pairing-result-pending-mac", model: pairingResultPendingMac),
        NamedPairingState(slug: "49-pairing-result-wrong-code", model: pairingResultWrongCode),
        NamedPairingState(slug: "50-pairing-result-code-expired", model: pairingResultCodeExpired),
        NamedPairingState(slug: "51-pairing-result-mac-busy", model: pairingResultMacBusy),
        NamedPairingState(slug: "52-pairing-result-mac-unreachable", model: pairingResultMacNotReachable),
    ]
}
