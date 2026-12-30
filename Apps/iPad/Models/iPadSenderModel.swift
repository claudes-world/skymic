// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

/// Visual emphasis for status indicators, badges, and guidance banners.
public enum IndicatorTone: Equatable, Sendable {
    case live
    case active
    case neutral
    case caution
    case warning
    case critical
}

/// A single status row shown in the five-indicator overview.
public struct IndicatorReading: Equatable, Sendable {
    public let label: String
    public let value: String
    public let tone: IndicatorTone
    public let symbolName: String

    public init(label: String, value: String, tone: IndicatorTone, symbolName: String) {
        self.label = label
        self.value = value
        self.tone = tone
        self.symbolName = symbolName
    }
}

/// Contextual single-tap action offered by a guidance banner.
public enum GuidanceAction: Equatable, Sendable {
    case openSettings
    case pairMac
    case pairAgain
    case retryCredentialLoad
    case dismissNotice

    public var buttonTitle: String {
        switch self {
        case .openSettings:
            return "Open Settings"
        case .pairMac:
            return "Pair Mac"
        case .pairAgain:
            return "Pair Again"
        case .retryCredentialLoad:
            return "Retry"
        case .dismissNotice:
            return "Dismiss"
        }
    }

    public var symbolName: String {
        switch self {
        case .openSettings:
            return "gear"
        case .pairMac, .pairAgain:
            return "link"
        case .retryCredentialLoad:
            return "arrow.clockwise"
        case .dismissNotice:
            return "xmark"
        }
    }
}

/// Plain-language status banner telling the user what is happening and the one thing they can do.
public struct GuidanceBanner: Equatable, Sendable {
    public let title: String
    public let message: String
    public let tone: IndicatorTone
    public let symbolName: String
    public let action: GuidanceAction?

    public init(
        title: String,
        message: String,
        tone: IndicatorTone,
        symbolName: String,
        action: GuidanceAction? = nil
    ) {
        self.title = title
        self.message = message
        self.tone = tone
        self.symbolName = symbolName
        self.action = action
    }
}

/// Display-safe summary of the paired Mac. Secret key material never enters UI models.
public struct PairedMacSummary: Equatable, Sendable {
    public let revision: UUID
    public let name: String
    public let endpoint: String
    public let pendingMacConfirmation: Bool

    public init(
        revision: UUID,
        name: String,
        endpoint: String,
        pendingMacConfirmation: Bool = false
    ) {
        self.revision = revision
        self.name = name
        self.endpoint = endpoint
        self.pendingMacConfirmation = pendingMacConfirmation
    }
}

/// Network quality readings for the active link (round trip and packet loss).
public struct NetworkQualityMetrics: Equatable, Sendable {
    public let roundTripMs: Double?
    /// True when the displayed WebRTC round-trip reading's response count has not recently changed.
    public let roundTripStale: Bool
    public let packetLossPercent: Double?

    public init(
        roundTripMs: Double? = nil,
        roundTripStale: Bool = false,
        packetLossPercent: Double? = nil
    ) {
        self.roundTripMs = roundTripMs
        self.roundTripStale = roundTripStale
        self.packetLossPercent = packetLossPercent
    }

    public static let empty = NetworkQualityMetrics()

    public var hasReadings: Bool {
        let validRTT = roundTripMs.map { $0.isFinite && $0 >= 0 } ?? false
        let validLoss = packetLossPercent.map { $0.isFinite && $0 >= 0 } ?? false
        return validRTT || validLoss
    }

    public var formattedRoundTrip: String {
        guard let roundTripMs, roundTripMs.isFinite, roundTripMs >= 0 else { return "—" }
        let base: String
        if roundTripMs < 10.0 {
            base = String(format: "%.1f ms", roundTripMs)
        } else {
            base = String(format: "%.0f ms", roundTripMs.rounded())
        }
        return roundTripStale ? "\(base) (old)" : base
    }

    public var formattedPacketLoss: String {
        guard let packetLossPercent, packetLossPercent.isFinite, packetLossPercent >= 0 else { return "—" }
        return String(format: "%.1f%%", min(packetLossPercent, 100.0))
    }

    public var isRoundTripElevated: Bool {
        guard let roundTripMs, roundTripMs.isFinite else { return false }
        return roundTripMs >= 200.0
    }

    public var isPacketLossElevated: Bool {
        guard let packetLossPercent, packetLossPercent.isFinite else { return false }
        return packetLossPercent >= 2.0
    }

    public var qualityLabel: String {
        guard hasReadings else { return "—" }
        let rtt = roundTripMs ?? 0
        let loss = packetLossPercent ?? 0
        if loss >= 5.0 || rtt >= 300.0 {
            return "Poor"
        }
        if loss >= 2.0 || rtt >= 180.0 {
            return "Fair"
        }
        return "Good"
    }

    public var qualityTone: IndicatorTone {
        guard hasReadings else { return .neutral }
        let rtt = roundTripMs ?? 0
        let loss = packetLossPercent ?? 0
        if loss >= 5.0 || rtt >= 300.0 {
            return .critical
        }
        if loss >= 2.0 || rtt >= 180.0 {
            return .warning
        }
        return .live
    }
}

/// Snapshot of the incumbent link state needed to evaluate `SenderMachine`'s sending and output rules.
public struct ActiveLinkSnapshot: Equatable, Sendable {
    public let committed: Bool
    public let iceConnected: Bool
    public let dtlsConnected: Bool
    public let boundaryMatches: Bool
    public let selectedByMac: Bool
    public let macOutputAvailable: Bool
    public let healthy: Bool
    public let hasHealthReport: Bool
    /// Elapsed milliseconds since the Mac last reported advancing audio packet count (`rx`),
    /// or `nil` if the Mac has not yet reported new audio for the current capture run.
    public let lastAudioReportAgeMs: UInt64?

    public init(
        committed: Bool,
        iceConnected: Bool,
        dtlsConnected: Bool,
        boundaryMatches: Bool,
        selectedByMac: Bool,
        macOutputAvailable: Bool,
        healthy: Bool,
        hasHealthReport: Bool = true,
        lastAudioReportAgeMs: UInt64?
    ) {
        self.committed = committed
        self.iceConnected = iceConnected
        self.dtlsConnected = dtlsConnected
        self.boundaryMatches = boundaryMatches
        self.selectedByMac = selectedByMac
        self.macOutputAvailable = macOutputAvailable
        self.healthy = healthy
        self.hasHealthReport = hasHealthReport
        self.lastAudioReportAgeMs = lastAudioReportAgeMs
    }

    /// Boundary readiness: answer committed, ICE connected, DTLS connected, and selected UDP pair verified.
    public var isBoundaryVerified: Bool {
        committed && iceConnected && dtlsConnected && boundaryMatches
    }

    /// True only when the Mac reported advancing received audio packets within the 1.5 s freshness window.
    public var hasFreshAudioReport: Bool {
        guard let age = lastAudioReportAgeMs else { return false }
        return age <= iPadSenderModel.sendingIndicatorMaxAudioAgeMs
    }
}

/// Sender connection phase.
public enum SenderConnectionPhase: Equatable, Sendable {
    case unpaired
    case stopped
    case waitingForPermission
    case waitingForActivation
    case waitingForMicrophone
    case connecting
    case verifying
    case connected
    case recheckingBoundary
    case recovering
}

/// Cause of an active automatic recovery attempt.
public enum RecoveryReason: Equatable, Sendable {
    case audioStalled
    case reportsStalled
    case connectionDropped
    case udpMayBeRestricted
    case macBusy
    case noTailscalePath
    case versionMismatch
    case macInternalError
    case notRecognisedRetrying
    case pairingRevoked
    case remoteBoundaryMismatch

    public func banner(macName: String) -> GuidanceBanner {
        switch self {
        case .audioStalled:
            return GuidanceBanner(
                title: "Audio Stalled",
                message: "\(macName) stopped reporting new audio packets. Reconnecting automatically; check Tailscale on both devices if this does not clear.",
                tone: .warning,
                symbolName: "arrow.triangle.2.circlepath"
            )
        case .reportsStalled:
            return GuidanceBanner(
                title: "No Status from Mac",
                message: "No status updates have arrived from \(macName). Reconnecting automatically; check that your Mac is awake and Tailscale is connected.",
                tone: .warning,
                symbolName: "arrow.triangle.2.circlepath"
            )
        case .connectionDropped:
            return GuidanceBanner(
                title: "Connection Dropped",
                message: "The connection to \(macName) dropped. Reconnecting automatically; check that your Mac is awake and Tailscale is connected.",
                tone: .warning,
                symbolName: "arrow.triangle.2.circlepath"
            )
        case .udpMayBeRestricted:
            return GuidanceBanner(
                title: "Possible UDP Restriction",
                message: "Audio could not connect directly over Tailscale, which can happen on networks that block UDP. Retrying automatically; switch networks if this continues.",
                tone: .warning,
                symbolName: "exclamationmark.triangle.fill"
            )
        case .macBusy:
            return GuidanceBanner(
                title: "\(macName) Is Busy",
                message: "\(macName) is busy with another connection attempt. Retrying automatically in a moment.",
                tone: .caution,
                symbolName: "hourglass"
            )
        case .noTailscalePath:
            return GuidanceBanner(
                title: "No Tailscale Path Found",
                message: "No usable Tailscale path was available for audio. Retrying automatically; check that Tailscale is connected on both devices.",
                tone: .warning,
                symbolName: "network.slash"
            )
        case .versionMismatch:
            return GuidanceBanner(
                title: "Update SkyMic",
                message: "SkyMic on this device and \(macName) do not match versions. Update SkyMic on both devices.",
                tone: .critical,
                symbolName: "arrow.down.circle.fill"
            )
        case .macInternalError:
            return GuidanceBanner(
                title: "Mac Could Not Accept Connection",
                message: "\(macName) reported an internal error while starting the session. Retrying automatically; restart SkyMic on your Mac if this persists.",
                tone: .warning,
                symbolName: "exclamationmark.triangle.fill"
            )
        case .notRecognisedRetrying:
            return GuidanceBanner(
                title: "\(macName) Did Not Recognise This Device",
                message: "Retrying every 5 seconds without erasing your pairing. If you removed this device on your Mac, pair again.",
                tone: .warning,
                symbolName: "person.crop.circle.badge.questionmark",
                action: .pairAgain
            )
        case .pairingRevoked:
            return GuidanceBanner(
                title: "Pairing Removed on \(macName)",
                message: "\(macName) closed the connection because this pairing was revoked. Pair again with your Mac.",
                tone: .critical,
                symbolName: "link.badge.plus",
                action: .pairAgain
            )
        case .remoteBoundaryMismatch:
            return GuidanceBanner(
                title: "Mac Connection Left Tailscale",
                message: "Closed the connection because \(macName)'s path did not stay on Tailscale. Retrying over Tailscale; check Tailscale on your Mac.",
                tone: .critical,
                symbolName: "lock.shield.fill"
            )
        }
    }
}

/// Reason the sender halted and returned to stopped.
public enum HaltReason: Equatable, Sendable {
    case permissionDenied
    case audioServicesReset
    case hardwareFailure(CaptureFailure)
    case unexpectedMicrophoneStop
    case microphoneStartFailed(CaptureFailure)
    case pairingRevoked
    case notRecognisedRepeated
    case localBoundaryViolation
    case pairingRemoved
    case pairingChanged(newMacName: String?)
    case foregroundRequired
    case pairingRequired

    public func banner(macName: String?) -> GuidanceBanner {
        let target = macName ?? "your Mac"
        switch self {
        case .permissionDenied:
            return GuidanceBanner(
                title: "Microphone Access Turned Off",
                message: "Allow Microphone access for SkyMic in Settings, then return here and tap Start.",
                tone: .critical,
                symbolName: "mic.slash.fill",
                action: .openSettings
            )
        case .audioServicesReset:
            return GuidanceBanner(
                title: "Audio Service Restarted",
                message: "The system audio service restarted and stopped the microphone. Tap Start to send again.",
                tone: .warning,
                symbolName: "exclamationmark.triangle.fill"
            )
        case .hardwareFailure(let failure):
            return GuidanceBanner(
                title: "Microphone Hardware Error",
                message: failure.displayText,
                tone: .critical,
                symbolName: "exclamationmark.octagon.fill"
            )
        case .unexpectedMicrophoneStop:
            return GuidanceBanner(
                title: "Microphone Stopped Unexpectedly",
                message: "Microphone capture turned off unexpectedly. Tap Start to begin sending again.",
                tone: .warning,
                symbolName: "mic.slash.fill"
            )
        case .microphoneStartFailed(let failure):
            return GuidanceBanner(
                title: "Could Not Start Microphone",
                message: failure.displayText,
                tone: .critical,
                symbolName: "exclamationmark.octagon.fill"
            )
        case .pairingRevoked:
            return GuidanceBanner(
                title: "Pairing Revoked on \(target)",
                message: "\(target) revoked pairing. Pair again or tap Start to retry.",
                tone: .critical,
                symbolName: "link.badge.plus",
                action: .pairAgain
            )
        case .notRecognisedRepeated:
            return GuidanceBanner(
                title: "\(target) Did Not Recognise This Device",
                message: "Your pairing was kept, but \(target) refused several attempts. Pair again or tap Start to retry.",
                tone: .critical,
                symbolName: "link.badge.plus",
                action: .pairAgain
            )
        case .localBoundaryViolation:
            return GuidanceBanner(
                title: "Stopped — Left Tailscale",
                message: "SkyMic stopped because audio was no longer staying on Tailscale. Check Tailscale on this device, then tap Start.",
                tone: .critical,
                symbolName: "lock.shield.fill"
            )
        case .pairingRemoved:
            return GuidanceBanner(
                title: "Paired Mac Removed",
                message: "Sending stopped because the paired Mac was removed. Pair a Mac to send your microphone.",
                tone: .neutral,
                symbolName: "link",
                action: .pairMac
            )
        case .pairingChanged(let newMacName):
            let destination = newMacName ?? "the new Mac"
            return GuidanceBanner(
                title: "Paired Mac Changed",
                message: "Sending stopped after switching to \(destination). Tap Start to connect.",
                tone: .active,
                symbolName: "arrow.left.arrow.right"
            )
        case .foregroundRequired:
            return GuidanceBanner(
                title: "Open SkyMic to Start",
                message: "iOS only allows starting the microphone while SkyMic is open on screen. Bring SkyMic to the front and tap Start.",
                tone: .warning,
                symbolName: "ipad.and.iphone"
            )
        case .pairingRequired:
            return GuidanceBanner(
                title: "No Paired Mac",
                message: "Pair with your Mac over Tailscale before tapping Start.",
                tone: .neutral,
                symbolName: "link",
                action: .pairMac
            )
        }
    }
}

/// Visual tone for the floating Picture-in-Picture window status indicator.
public enum FloatingControlStatusTone: Equatable, Sendable {
    case open
    case suspended
    case unavailable
    case neutral
}

/// Plain UI presentation state for the optional floating Picture-in-Picture control section.
public struct FloatingControlSectionModel: Equatable, Sendable {
    public let isEnabled: Bool
    public let isSupported: Bool
    public let isPictureInPicturePossible: Bool
    public let isWindowOpen: Bool
    public let statusText: String
    public let statusTone: FloatingControlStatusTone
    public let footerText: String

    public init(
        isEnabled: Bool,
        isSupported: Bool,
        isPictureInPicturePossible: Bool,
        isWindowOpen: Bool,
        statusText: String,
        statusTone: FloatingControlStatusTone,
        footerText: String
    ) {
        self.isEnabled = isEnabled
        self.isSupported = isSupported
        self.isPictureInPicturePossible = isPictureInPicturePossible
        self.isWindowOpen = isWindowOpen
        self.statusText = statusText
        self.statusTone = statusTone
        self.footerText = footerText
    }

    public static let disabled = FloatingControlSectionModel(
        isEnabled: false,
        isSupported: true,
        isPictureInPicturePossible: false,
        isWindowOpen: false,
        statusText: "Off",
        statusTone: .neutral,
        footerText: "Show a floating window to mute over other apps. Closing the window mutes the microphone."
    )
}

/// Plain immutable model read by the linked iPad/iPhone sender screen.
/// Contains no networking, audio, or secret key material.
public struct iPadSenderModel: Equatable, Sendable {
    /// `SenderMachine` audio freshness window (1.5 s) for the `Sending` indicator,
    /// distinct from the 3.0 s recovery watchdogs.
    public static let sendingIndicatorMaxAudioAgeMs: UInt64 = 1_500

    public let pairedMac: PairedMacSummary?
    public let wanted: Bool
    public let foreground: Bool
    public let muted: Bool
    public let captureStarted: Bool
    public let isAudioInterrupted: Bool
    public let confirmedCaptureMuted: Bool
    public let captureEpoch: UInt64
    public let muteOrder: UInt64
    public let everConnected: Bool
    public let capture: CaptureState
    public let inputLevelDBFS: Double?
    public let connectionPhase: SenderConnectionPhase
    public let activeLink: ActiveLinkSnapshot?
    public let recoveryReason: RecoveryReason?
    public let haltReason: HaltReason?
    public let storeErrorMessage: String?
    public let routeRestartNotice: String?
    public let credentialMetadataUnavailable: Bool
    public let networkQuality: NetworkQualityMetrics
    public let settings: CaptureSettings
    public let floatingControl: FloatingControlSectionModel

    public init(
        pairedMac: PairedMacSummary? = nil,
        wanted: Bool = false,
        foreground: Bool = true,
        muted: Bool = false,
        captureStarted: Bool? = nil,
        isAudioInterrupted: Bool = false,
        confirmedCaptureMuted: Bool? = nil,
        captureEpoch: UInt64 = 0,
        muteOrder: UInt64 = 0,
        everConnected: Bool = false,
        capture: CaptureState = .off,
        inputLevelDBFS: Double? = nil,
        connectionPhase: SenderConnectionPhase = .unpaired,
        activeLink: ActiveLinkSnapshot? = nil,
        recoveryReason: RecoveryReason? = nil,
        haltReason: HaltReason? = nil,
        storeErrorMessage: String? = nil,
        routeRestartNotice: String? = nil,
        credentialMetadataUnavailable: Bool = false,
        networkQuality: NetworkQualityMetrics = .empty,
        settings: CaptureSettings = CaptureSettings(),
        floatingControl: FloatingControlSectionModel = .disabled
    ) {
        self.pairedMac = pairedMac
        self.wanted = wanted
        self.foreground = foreground
        self.muted = muted
        self.captureStarted = captureStarted ?? (
            wanted
                && capture != .off
                && connectionPhase != .waitingForPermission
                && connectionPhase != .waitingForActivation
        )
        self.isAudioInterrupted = isAudioInterrupted
        self.confirmedCaptureMuted = confirmedCaptureMuted ?? muted
        self.captureEpoch = captureEpoch
        self.muteOrder = muteOrder
        self.everConnected = everConnected
        self.capture = capture
        self.inputLevelDBFS = inputLevelDBFS
        self.connectionPhase = connectionPhase
        self.activeLink = activeLink
        self.recoveryReason = recoveryReason
        self.haltReason = haltReason
        self.storeErrorMessage = storeErrorMessage
        self.routeRestartNotice = routeRestartNotice
        self.credentialMetadataUnavailable = credentialMetadataUnavailable
        self.networkQuality = networkQuality
        self.settings = settings
        self.floatingControl = floatingControl
    }

    public func withFloatingControl(_ floatingControl: FloatingControlSectionModel) -> iPadSenderModel {
        iPadSenderModel(
            pairedMac: pairedMac,
            wanted: wanted,
            foreground: foreground,
            muted: muted,
            captureStarted: captureStarted,
            isAudioInterrupted: isAudioInterrupted,
            confirmedCaptureMuted: confirmedCaptureMuted,
            captureEpoch: captureEpoch,
            muteOrder: muteOrder,
            everConnected: everConnected,
            capture: capture,
            inputLevelDBFS: inputLevelDBFS,
            connectionPhase: connectionPhase,
            activeLink: activeLink,
            recoveryReason: recoveryReason,
            haltReason: haltReason,
            storeErrorMessage: storeErrorMessage,
            routeRestartNotice: routeRestartNotice,
            credentialMetadataUnavailable: credentialMetadataUnavailable,
            networkQuality: networkQuality,
            settings: settings,
            floatingControl: floatingControl
        )
    }

    /// Maps a `MicLinkCore.MachineState` snapshot into the view model without keeping any secret keys.
    public static func from(
        machineState: MachineState,
        pairedMac: PairedMacSummary?,
        inputLevelDBFS: Double?,
        networkQuality: NetworkQualityMetrics,
        settings: CaptureSettings,
        nowMs: UInt64,
        muteOrder: UInt64 = 0,
        isAudioInterrupted: Bool = false,
        confirmedCaptureMuted: Bool? = nil,
        recoveryReason: RecoveryReason? = nil,
        haltReason: HaltReason? = nil,
        storeErrorMessage: String? = nil,
        routeRestartNotice: String? = nil,
        credentialMetadataUnavailable: Bool = false
    ) -> iPadSenderModel {
        let mappedLink: ActiveLinkSnapshot?
        if let active = machineState.active {
            let boundaryMatches = active.boundary != nil && active.selected == active.boundary
            let audioAge: UInt64?
            if let lastAudio = active.lastAudio, nowMs >= lastAudio {
                audioAge = nowMs - lastAudio
            } else {
                audioAge = nil
            }
            mappedLink = ActiveLinkSnapshot(
                committed: active.committed,
                iceConnected: active.ice,
                dtlsConnected: active.dtls,
                boundaryMatches: boundaryMatches,
                selectedByMac: active.chosen,
                macOutputAvailable: active.output,
                healthy: active.healthy,
                hasHealthReport: active.lastReport != nil,
                lastAudioReportAgeMs: audioAge
            )
        } else {
            mappedLink = nil
        }

        let phase: SenderConnectionPhase
        if !machineState.wanted {
            phase = pairedMac == nil ? .unpaired : .stopped
        } else if !machineState.captureStarted && machineState.permission == .pending {
            // Check permission-pending & granted-but-inactive BEFORE `.waitingForMicrophone`.
            phase = .waitingForPermission
        } else if !machineState.captureStarted && machineState.permission == .granted && !machineState.foreground {
            phase = .waitingForActivation
        } else if let active = machineState.active, active.healthy {
            phase = (mappedLink?.isBoundaryVerified == true) ? .connected : .recheckingBoundary
        } else if let active = machineState.active,
                  active.committed,
                  mappedLink?.isBoundaryVerified == false,
                  machineState.staged == nil,
                  machineState.seekingSince == nil {
            phase = .recheckingBoundary
        } else if machineState.staged?.phase == .verifying {
            phase = .verifying
        } else if machineState.seekingSince == nil && machineState.staged == nil && machineState.active == nil {
            phase = .waitingForMicrophone
        } else {
            phase = machineState.everConnected ? .recovering : .connecting
        }

        // the protocol: clear telemetry when halted/stopped.
        let effectiveQuality = machineState.wanted ? networkQuality : .empty
        let effectiveLevel = (machineState.wanted && machineState.capture == .running) ? inputLevelDBFS : nil

        return iPadSenderModel(
            pairedMac: pairedMac,
            wanted: machineState.wanted,
            foreground: machineState.foreground,
            muted: machineState.muted,
            captureStarted: machineState.captureStarted,
            isAudioInterrupted: isAudioInterrupted,
            confirmedCaptureMuted: confirmedCaptureMuted ?? machineState.muted,
            captureEpoch: machineState.epoch,
            muteOrder: muteOrder,
            everConnected: machineState.everConnected,
            capture: machineState.capture,
            inputLevelDBFS: effectiveLevel,
            connectionPhase: phase,
            activeLink: mappedLink,
            recoveryReason: machineState.wanted ? recoveryReason : nil,
            haltReason: machineState.wanted ? nil : haltReason,
            storeErrorMessage: storeErrorMessage,
            routeRestartNotice: routeRestartNotice,
            credentialMetadataUnavailable: credentialMetadataUnavailable,
            networkQuality: effectiveQuality,
            settings: settings
        )
    }

    // MARK: - Core SenderMachine Rules

    /// True when the full verified audio link to the Mac is up and delivering fresh audio packets
    /// (identical to `isSending` except allowing `muted == true`, since muted capture keeps
    /// sending silence over the live verified link).
    public var isAudioPathActiveToMac: Bool {
        guard wanted,
              capture == .running,
              let link = activeLink,
              link.healthy,
              link.isBoundaryVerified,
              link.selectedByMac,
              link.macOutputAvailable,
              link.hasFreshAudioReport
        else {
            return false
        }
        return true
    }

    /// `SenderMachine`'s exact `isSending` rule:
    /// true only when wanted, capture is running, not muted, link is healthy,
    /// boundary verified, selected by the Mac, Mac output is available,
    /// and the Mac reported new audio packets within 1.5 seconds.
    public var isSending: Bool {
        isAudioPathActiveToMac && !muted
    }

    /// True while starting up capture or opening/verifying the initial link before audio flows.
    public var isStartingOrConnectingForFloating: Bool {
        guard wanted, !isAudioPathActiveToMac else { return false }
        if capture == .starting || capture == .recovering {
            return true
        }
        switch connectionPhase {
        case .waitingForPermission, .waitingForActivation, .waitingForMicrophone, .connecting, .verifying:
            return true
        case .unpaired, .stopped, .connected, .recheckingBoundary, .recovering:
            return false
        }
    }

    public var isCaptureKnownPause: Bool {
        switch capture {
        case .starting, .recovering, .interrupted, .noInputAvailable, .microphoneCoveredOrMuted, .needsForeground:
            return true
        case .off, .running, .permissionDenied, .needsUserStart, .hardwareFailure:
            return false
        }
    }

    public var canStart: Bool {
        !wanted && pairedMac != nil
    }

    public var canStop: Bool {
        wanted
    }

    /// Single shared rule for whether unmuting while running (`wanted == true`) is accepted now
    /// by `SenderEffectRunner`, used directly by the runner, the app view model, and `LiveActivityManager`.
    public static func canUnmuteWhileRunning(
        wanted: Bool,
        captureStarted: Bool,
        capture: CaptureState,
        isAudioInterrupted: Bool,
        muted: Bool,
        confirmedCaptureMuted: Bool
    ) -> Bool {
        wanted
            && captureStarted
            && capture == .running
            && !isAudioInterrupted
            && muted
            && confirmedCaptureMuted
    }

    /// Single shared rule for whether the main app's Unmute button is accepted now by `SenderEffectRunner`.
    /// Deliberate unmute while stopped (`!wanted`) remains allowed; while started (`wanted`), delegates
    /// to `canUnmuteWhileRunning`.
    public static func canUnmuteInApp(
        wanted: Bool,
        captureStarted: Bool,
        capture: CaptureState,
        isAudioInterrupted: Bool,
        muted: Bool,
        confirmedCaptureMuted: Bool
    ) -> Bool {
        guard muted else { return false }
        if !wanted {
            return true
        }
        return canUnmuteWhileRunning(
            wanted: wanted,
            captureStarted: captureStarted,
            capture: capture,
            isAudioInterrupted: isAudioInterrupted,
            muted: muted,
            confirmedCaptureMuted: confirmedCaptureMuted
        )
    }

    /// True when the main app's Mute/Unmute button is enabled.
    /// Mute (`!muted`) is unconditional; Unmute (`muted`) matches the runner's exact acceptance rule.
    public var canToggleMuteInApp: Bool {
        if !muted {
            return true
        }
        return Self.canUnmuteInApp(
            wanted: wanted,
            captureStarted: captureStarted,
            capture: capture,
            isAudioInterrupted: isAudioInterrupted,
            muted: muted,
            confirmedCaptureMuted: confirmedCaptureMuted
        )
    }

    /// Short plain reason shown when the main app's Unmute button is disabled (`nil` when enabled).
    public var unmuteDisabledReason: String? {
        guard muted, !canToggleMuteInApp else { return nil }
        if isAudioInterrupted && capture == .running {
            return "Microphone is paused by an interruption"
        }
        if !captureStarted {
            switch connectionPhase {
            case .waitingForPermission:
                return "Allow microphone access to unmute"
            case .waitingForActivation:
                return "Open SkyMic to resume microphone"
            default:
                return "Starting microphone"
            }
        }
        switch capture {
        case .starting:
            return "Starting microphone"
        case .recovering:
            return "Restarting microphone"
        case .interrupted(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased()
            let isSpecific = !trimmed.isEmpty
                && lowered != "system interruption"
                && lowered != "interrupted"
                && lowered != "unknown"
                && lowered != "audio route disconnected"
            return isSpecific ? "Paused by \(trimmed)" : "Microphone is paused"
        case .noInputAvailable:
            return "No microphone available"
        case .microphoneCoveredOrMuted(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Microphone is covered or muted" : trimmed
        case .needsForeground:
            return "Open SkyMic to resume microphone"
        case .off, .permissionDenied, .needsUserStart, .hardwareFailure:
            return "Microphone is not running"
        case .running:
            return "Waiting for microphone state"
        }
    }

    // MARK: - Input Level Presentation

    /// Maps -60...0 dBFS to 0...1. Returns 0 when muted, paused, or stopped so silence is unmistakable.
    public var normalizedInputLevel: Double {
        guard wanted, capture == .running, !muted, let level = inputLevelDBFS, level.isFinite else {
            return 0
        }
        let clamped = min(max(level, -60.0), 0.0)
        return (clamped + 60.0) / 60.0
    }

    public var inputLevelReadout: String {
        if !wanted {
            return "—"
        }
        if muted {
            return "Muted"
        }
        switch capture {
        case .running:
            guard let level = inputLevelDBFS, level.isFinite else { return "—" }
            if level <= -60.0 {
                return "Silent"
            }
            return String(format: "%.0f dB", level.rounded())
        case .starting:
            return "Starting…"
        case .recovering:
            return "Recovering…"
        case .interrupted, .noInputAvailable, .microphoneCoveredOrMuted, .needsForeground:
            return "Paused"
        case .off, .permissionDenied, .needsUserStart, .hardwareFailure:
            return "—"
        }
    }

    // MARK: - Five Separate Indicators

    /// Indicator 1: Microphone capture state (all 11 CaptureState cases including recovering + mute).
    public var microphoneIndicator: IndicatorReading {
        switch capture {
        case .off:
            return IndicatorReading(label: "Microphone", value: "Off", tone: .neutral, symbolName: "mic.slash")
        case .starting:
            return IndicatorReading(label: "Microphone", value: "Starting", tone: .active, symbolName: "mic")
        case .recovering:
            return IndicatorReading(label: "Microphone", value: "Recovering", tone: .warning, symbolName: "arrow.triangle.2.circlepath")
        case .running:
            if muted {
                return IndicatorReading(label: "Microphone", value: "Muted", tone: .caution, symbolName: "mic.slash.fill")
            }
            return IndicatorReading(label: "Microphone", value: "Active", tone: .live, symbolName: "mic.fill")
        case .interrupted:
            return IndicatorReading(label: "Microphone", value: "Interrupted", tone: .warning, symbolName: "pause.circle.fill")
        case .noInputAvailable:
            return IndicatorReading(label: "Microphone", value: "No Input", tone: .warning, symbolName: "mic.badge.xmark")
        case .microphoneCoveredOrMuted:
            return IndicatorReading(label: "Microphone", value: "Covered or Muted", tone: .warning, symbolName: "mic.slash.fill")
        case .needsForeground:
            return IndicatorReading(label: "Microphone", value: "Open SkyMic", tone: .warning, symbolName: "ipad.and.iphone")
        case .permissionDenied:
            return IndicatorReading(label: "Microphone", value: "Permission Denied", tone: .critical, symbolName: "hand.raised.fill")
        case .needsUserStart:
            return IndicatorReading(label: "Microphone", value: "Audio Reset", tone: .critical, symbolName: "exclamationmark.triangle.fill")
        case .hardwareFailure:
            return IndicatorReading(label: "Microphone", value: "Hardware Error", tone: .critical, symbolName: "exclamationmark.octagon.fill")
        }
    }

    /// Indicator 2: Connection state.
    public var connectionIndicator: IndicatorReading {
        switch connectionPhase {
        case .unpaired:
            return IndicatorReading(label: "Connection", value: "Not Paired", tone: .neutral, symbolName: "link")
        case .stopped:
            return IndicatorReading(label: "Connection", value: "Disconnected", tone: .neutral, symbolName: "bolt.slash")
        case .waitingForPermission:
            return IndicatorReading(label: "Connection", value: "Waiting for Permission", tone: .active, symbolName: "hand.raised")
        case .waitingForActivation:
            return IndicatorReading(label: "Connection", value: "Open SkyMic", tone: .warning, symbolName: "ipad.and.iphone")
        case .waitingForMicrophone:
            return IndicatorReading(label: "Connection", value: "Waiting for Mic", tone: .active, symbolName: "clock")
        case .connecting:
            return IndicatorReading(label: "Connection", value: "Connecting", tone: .active, symbolName: "antenna.radiowaves.left.and.right")
        case .verifying:
            return IndicatorReading(label: "Connection", value: "Verifying", tone: .active, symbolName: "checkmark.shield")
        case .connected:
            return IndicatorReading(label: "Connection", value: "Connected", tone: .live, symbolName: "checkmark.circle.fill")
        case .recheckingBoundary:
            return IndicatorReading(label: "Connection", value: "Re-checking Route", tone: .warning, symbolName: "lock.shield")
        case .recovering:
            return IndicatorReading(label: "Connection", value: "Recovering", tone: .warning, symbolName: "arrow.triangle.2.circlepath")
        }
    }

    /// Indicator 3: Sending state, strictly governed by `SenderMachine`'s rule (`isSending`).
    public var sendingIndicator: IndicatorReading {
        if isSending {
            return IndicatorReading(label: "Sending", value: "Sending", tone: .live, symbolName: "waveform")
        }
        guard wanted else {
            return IndicatorReading(label: "Sending", value: "Off", tone: .neutral, symbolName: "waveform")
        }
        if muted {
            return IndicatorReading(label: "Sending", value: "Muted", tone: .caution, symbolName: "speaker.slash.fill")
        }
        if isCaptureKnownPause {
            return IndicatorReading(label: "Sending", value: "Paused", tone: .caution, symbolName: "pause.circle")
        }
        if connectionPhase == .recheckingBoundary {
            return IndicatorReading(label: "Sending", value: "Paused", tone: .warning, symbolName: "lock.shield")
        }
        if let link = activeLink, link.healthy, link.isBoundaryVerified, link.selectedByMac {
            if !link.macOutputAvailable {
                return IndicatorReading(label: "Sending", value: "No Mac Output", tone: .critical, symbolName: "speaker.slash.fill")
            }
            if !link.hasFreshAudioReport {
                return IndicatorReading(label: "Sending", value: "Waiting for Mac", tone: .warning, symbolName: "clock")
            }
        }
        return IndicatorReading(label: "Sending", value: "Not Sending", tone: .neutral, symbolName: "waveform")
    }

    /// Indicator 4: Mac audio device output availability reported via control health messages.
    public var macOutputIndicator: IndicatorReading {
        guard wanted, let link = activeLink, link.hasHealthReport else {
            return IndicatorReading(label: "Mac Output", value: "—", tone: .neutral, symbolName: "hifispeaker")
        }
        if link.macOutputAvailable {
            return IndicatorReading(label: "Mac Output", value: "Ready", tone: .live, symbolName: "hifispeaker.fill")
        }
        return IndicatorReading(label: "Mac Output", value: "Unavailable", tone: .critical, symbolName: "speaker.slash.fill")
    }

    /// Indicator 5: Network quality summary (paired with explicit Round Trip and Loss readouts in the view).
    public var networkQualityIndicator: IndicatorReading {
        guard wanted, networkQuality.hasReadings else {
            return IndicatorReading(label: "Network Quality", value: "—", tone: .neutral, symbolName: "wifi")
        }
        let symbol: String
        switch networkQuality.qualityTone {
        case .live:
            symbol = "wifi"
        case .warning:
            symbol = "wifi.exclamationmark"
        case .critical:
            symbol = "wifi.exclamationmark"
        default:
            symbol = "wifi"
        }
        return IndicatorReading(
            label: "Network Quality",
            value: networkQuality.qualityLabel,
            tone: networkQuality.qualityTone,
            symbolName: symbol
        )
    }

    // MARK: - Top-Level Headline & Contextual Guidance

    public var primaryStatusTitle: String {
        if !wanted {
            if haltReason != nil {
                return "Stopped"
            }
            guard let mac = pairedMac else {
                return "Not Paired"
            }
            if mac.pendingMacConfirmation {
                return "Ready to Confirm"
            }
            return "Ready"
        }

        if isSending {
            return "Sending Audio"
        }
        if muted && connectionPhase == .connected {
            return "Muted"
        }
        if connectionPhase == .recheckingBoundary {
            return "Re-checking Tailscale"
        }
        if connectionPhase == .recovering {
            return "Recovering"
        }
        if isCaptureKnownPause {
            switch capture {
            case .starting:
                return "Starting Microphone"
            case .recovering:
                return "Recovering Microphone"
            case .interrupted:
                return "Microphone Interrupted"
            case .noInputAvailable:
                return "No Microphone Input"
            case .microphoneCoveredOrMuted:
                return "Microphone Covered"
            case .needsForeground:
                return "Open SkyMic"
            default:
                break
            }
        }
        switch connectionPhase {
        case .waitingForPermission:
            return "Waiting for Microphone Permission"
        case .waitingForActivation:
            return "Open SkyMic to Start"
        case .waitingForMicrophone:
            return "Starting Microphone"
        case .connecting:
            return "Connecting"
        case .verifying:
            return "Verifying Connection"
        case .connected:
            if activeLink?.macOutputAvailable == false {
                return "Mac Output Unavailable"
            }
            return "Waiting for Audio"
        case .recovering:
            return "Recovering"
        case .recheckingBoundary:
            return "Re-checking Tailscale"
        case .stopped:
            return "Stopped"
        case .unpaired:
            return "Not Paired"
        }
    }

    public var primaryStatusBadge: String {
        if isSending { return "Sending" }
        if !wanted {
            if haltReason != nil { return "Stopped" }
            return pairedMac == nil ? "Setup" : "Idle"
        }
        if muted && connectionPhase == .connected { return "Muted" }
        if connectionPhase == .recovering { return "Recovering" }
        if connectionPhase == .recheckingBoundary { return "Checking" }
        if isCaptureKnownPause {
            if capture == .recovering { return "Recovering" }
            if capture == .starting && !everConnected { return "Starting" }
            return "Paused"
        }
        switch connectionPhase {
        case .waitingForPermission:
            return "Permission"
        case .waitingForActivation:
            return "Open App"
        case .waitingForMicrophone, .connecting, .verifying:
            return "Connecting"
        case .connected:
            if activeLink?.macOutputAvailable == false { return "Attention" }
            return "Waiting"
        case .recovering:
            return "Recovering"
        case .recheckingBoundary:
            return "Checking"
        case .stopped, .unpaired:
            return "Idle"
        }
    }

    public var primaryStatusTone: IndicatorTone {
        if isSending { return .live }
        if !wanted {
            if let halt = haltReason {
                return halt.banner(macName: pairedMac?.name).tone
            }
            if pairedMac?.pendingMacConfirmation == true {
                return .caution
            }
            return .neutral
        }
        if muted && connectionPhase == .connected { return .caution }
        if connectionPhase == .recovering {
            return recoveryReason?.banner(macName: pairedMac?.name ?? "your Mac").tone ?? .warning
        }
        if connectionPhase == .recheckingBoundary { return .warning }
        if isCaptureKnownPause {
            return capture == .starting ? .active : .warning
        }
        if connectionPhase == .connected {
            if activeLink?.macOutputAvailable == false { return .critical }
            return .warning
        }
        return .active
    }

    public var primaryStatusSubtitle: String {
        let macName = pairedMac?.name ?? "your Mac"
        if !wanted {
            if pairedMac == nil {
                return "Pair with your Mac over Tailscale to send your microphone."
            }
            if pairedMac?.pendingMacConfirmation == true {
                return "Keep the app open on \(macName) and tap Start within 10 minutes to finish pairing."
            }
            if muted {
                return "Ready to send to \(macName). Microphone will start muted."
            }
            return "Tap Start to send your microphone to \(macName)."
        }

        if isSending {
            return "\(macName) is receiving audio on the Mac's audio device."
        }
        if muted && connectionPhase == .connected {
            return "Connected to \(macName). Silence is sent while muted so unmuting is immediate."
        }
        switch connectionPhase {
        case .waitingForPermission:
            return "Allow microphone access so SkyMic can begin sending to \(macName)."
        case .waitingForActivation:
            return "Return to SkyMic so iOS can start the microphone."
        case .waitingForMicrophone:
            return "Connection starts as soon as the microphone is running."
        case .connecting:
            return "Opening encrypted audio link to \(macName) over Tailscale."
        case .verifying:
            return "Checking Tailscale route and waiting for \(macName) to confirm audio."
        case .recheckingBoundary:
            return "Confirming the connection stays on Tailscale before resuming audio."
        case .recovering:
            return "Keeping the session active while reconnecting to \(macName)."
        case .connected:
            if activeLink?.macOutputAvailable == false {
                return "Connected to \(macName), but the Mac's audio device is unavailable."
            }
            if !isCaptureKnownPause {
                return "Connected to \(macName), waiting for it to report new audio packets."
            }
            return "Connection to \(macName) stays open while microphone is paused."
        case .stopped, .unpaired:
            return ""
        }
    }

    /// Plain-language guidance banner when user attention, recovery context, or a halt explanation is needed.
    public var guidanceBanner: GuidanceBanner? {
        let macName = pairedMac?.name ?? "your Mac"

        if let restartNotice = routeRestartNotice, !restartNotice.isEmpty {
            return GuidanceBanner(
                title: "Audio Stalled",
                message: restartNotice,
                tone: .warning,
                symbolName: "exclamationmark.triangle.fill"
            )
        }

        if credentialMetadataUnavailable {
            return GuidanceBanner(
                title: "Could Not Read Paired Mac",
                message: "SkyMic could not read your saved pairing from Keychain yet. Tap Retry to reload it.",
                tone: .warning,
                symbolName: "arrow.clockwise.circle.fill",
                action: .retryCredentialLoad
            )
        }

        if let storeError = storeErrorMessage, !storeError.isEmpty {
            let lower = storeError.lowercased()
            if lower.contains("read") || lower.contains("load") || lower.contains("reload") {
                return GuidanceBanner(
                    title: "Keychain Temporarily Unavailable",
                    message: "\(storeError) Tap Retry to reload your pairing.",
                    tone: .warning,
                    symbolName: "arrow.clockwise.circle.fill",
                    action: .retryCredentialLoad
                )
            }
            return GuidanceBanner(
                title: "Could Not Save Pairing Change",
                message: "\(storeError) Your current pairing was not changed. Try again.",
                tone: .critical,
                symbolName: "exclamationmark.triangle.fill",
                action: .dismissNotice
            )
        }

        if !wanted {
            if let halt = haltReason {
                return halt.banner(macName: pairedMac?.name)
            }
            if let mac = pairedMac, mac.pendingMacConfirmation {
                return GuidanceBanner(
                    title: "Finish Pairing with \(mac.name)",
                    message: "Your Mac may not have confirmed this pairing yet. Keep the app open on your Mac and tap Start within 10 minutes to finish pairing. If it does not connect, open Pair Device on your Mac for a new code.",
                    tone: .caution,
                    symbolName: "clock.badge.questionmark",
                    action: .pairAgain
                )
            }
            return nil
        }

        if let captureBanner = activeCaptureBanner {
            return captureBanner
        }

        if connectionPhase == .recheckingBoundary {
            return GuidanceBanner(
                title: "Re-checking Tailscale Route",
                message: "Your network changed. Sending pauses briefly while SkyMic verifies the connection is still on Tailscale.",
                tone: .warning,
                symbolName: "lock.shield"
            )
        }

        if let reason = recoveryReason {
            return reason.banner(macName: macName)
        }

        if connectionPhase == .recovering {
            return RecoveryReason.connectionDropped.banner(macName: macName)
        }

        if connectionPhase == .connected, let link = activeLink {
            if !link.macOutputAvailable {
                return GuidanceBanner(
                    title: "Audio Device Unavailable on \(macName)",
                    message: "\(macName) cannot play audio into the Mac's audio device right now. Open SkyMic on your Mac to check its audio device.",
                    tone: .critical,
                    symbolName: "speaker.slash.fill"
                )
            }
            if !muted && capture == .running && !link.hasFreshAudioReport {
                return GuidanceBanner(
                    title: "Waiting for \(macName) to Report New Audio",
                    message: "The connection is open, but \(macName) has not reported new audio in the last 1.5 seconds. Keep SkyMic running; it will reconnect automatically if audio stops.",
                    tone: .warning,
                    symbolName: "clock"
                )
            }
        }

        return nil
    }

    private var activeCaptureBanner: GuidanceBanner? {
        switch capture {
        case .recovering:
            return GuidanceBanner(
                title: "Restarting Microphone",
                message: "SkyMic is restarting the microphone after a gap or audio route change. Your connection stays open and sending resumes automatically.",
                tone: .warning,
                symbolName: "arrow.triangle.2.circlepath"
            )
        case .interrupted(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased()
            let isSpecific = !trimmed.isEmpty
                && lowered != "system interruption"
                && lowered != "interrupted"
                && lowered != "unknown"
                && lowered != "audio route disconnected"
            let message = isSpecific
                ? "Interrupted by \(trimmed). Sending resumes automatically when the interruption ends."
                : "Microphone capture is paused. Sending resumes automatically when it resumes."
            return GuidanceBanner(
                title: "Microphone Paused",
                message: message,
                tone: .warning,
                symbolName: "pause.circle.fill"
            )
        case .noInputAvailable:
            return GuidanceBanner(
                title: "No Microphone Available",
                message: "No microphone input is available right now. Connect a microphone or switch audio route; sending resumes automatically.",
                tone: .warning,
                symbolName: "mic.badge.xmark"
            )
        case .microphoneCoveredOrMuted(let detail):
            let reasonText = detail.isEmpty
                ? "The cover is closed or the hardware microphone switch is muted."
                : "\(detail)."
            return GuidanceBanner(
                title: "Microphone Covered or Muted",
                message: "\(reasonText) Uncover or unmute it to resume sending automatically.",
                tone: .warning,
                symbolName: "mic.slash.fill"
            )
        case .needsForeground:
            return GuidanceBanner(
                title: "Open SkyMic to Resume",
                message: "iOS paused background recording. Open SkyMic on screen and sending will resume automatically.",
                tone: .warning,
                symbolName: "ipad.and.iphone"
            )
        case .off, .starting, .running, .permissionDenied, .needsUserStart, .hardwareFailure:
            return nil
        }
    }
}
