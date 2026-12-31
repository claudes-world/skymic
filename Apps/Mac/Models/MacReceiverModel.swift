// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import MicLinkCore

/// Menu bar icon state shown in the macOS status bar for each receiver condition.
public enum MenuBarIconState: String, CaseIterable, Equatable, Sendable {
    case unpaired
    case waiting
    case connecting
    case receiving
    case senderMuted
    case muteUnknown
    case paused
    case stalled
    case attention
    case asleep

    public var symbolName: String {
        switch self {
        case .unpaired:
            return "mic.badge.plus"
        case .waiting:
            return "mic"
        case .connecting:
            return "waveform"
        case .receiving:
            return "mic.fill"
        case .senderMuted:
            return "mic.slash"
        case .muteUnknown:
            return "questionmark.circle"
        case .paused:
            return "pause.circle"
        case .stalled:
            return "exclamationmark.triangle"
        case .attention:
            return "exclamationmark.triangle.fill"
        case .asleep:
            return "moon.zzz"
        }
    }

    public var shortLabel: String {
        switch self {
        case .unpaired:
            return "Not Paired"
        case .waiting:
            return "Waiting"
        case .connecting:
            return "Connecting"
        case .receiving:
            return "Receiving"
        case .senderMuted:
            return "Muted"
        case .muteUnknown:
            return "Mute unknown"
        case .paused:
            return "Paused"
        case .stalled:
            return "Stalled"
        case .attention:
            return "Attention"
        case .asleep:
            return "Asleep"
        }
    }

    public var accessibilityLabel: String {
        switch self {
        case .unpaired:
            return "SkyMic: No paired device"
        case .waiting:
            return "SkyMic: Waiting for paired device"
        case .connecting:
            return "SkyMic: Connecting to paired device"
        case .receiving:
            return "SkyMic: Receiving audio"
        case .senderMuted:
            return "SkyMic: Connected, muted on device"
        case .muteUnknown:
            return "SkyMic: Mute unknown"
        case .paused:
            return "SkyMic: Connected, paused on device"
        case .stalled:
            return "SkyMic: Connection stalled"
        case .attention:
            return "SkyMic: Attention needed"
        case .asleep:
            return "SkyMic: Asleep"
        }
    }
}

/// Visual emphasis level for status pills and banners.
public enum StatusTone: Equatable, Sendable {
    case live
    case active
    case neutral
    case caution
    case warning
    case critical
}

/// Paired device metadata safe for display. Secret keys never enter UI models.
public struct PairedDeviceSummary: Equatable, Sendable {
    public let revision: UUID
    public let name: String
    public let remoteAddress: String?
    public let hasPendingReplacement: Bool

    public init(
        revision: UUID,
        name: String,
        remoteAddress: String? = nil,
        hasPendingReplacement: Bool = false
    ) {
        self.revision = revision
        self.name = name
        self.remoteAddress = remoteAddress
        self.hasPendingReplacement = hasPendingReplacement
    }
}

/// Known sender pause reasons reported over the control channel.
public enum SenderPauseReason: Equatable, Sendable {
    case starting
    case recovering
    case interrupted(String?)
    case noInputAvailable
    case microphoneCoveredOrMuted(String?)
    case needsForeground

    public init?(captureStateName: String?) {
        guard let name = captureStateName else { return nil }
        switch name {
        case CaptureStateWireName.name(for: .starting):
            self = .starting
        case CaptureStateWireName.name(for: .recovering):
            self = .recovering
        case CaptureStateWireName.name(for: .interrupted("")):
            self = .interrupted(nil)
        case CaptureStateWireName.name(for: .noInputAvailable):
            self = .noInputAvailable
        case CaptureStateWireName.name(for: .microphoneCoveredOrMuted("")):
            self = .microphoneCoveredOrMuted(nil)
        case CaptureStateWireName.name(for: .needsForeground):
            self = .needsForeground
        default:
            return nil
        }
    }

    public var headline: String {
        switch self {
        case .starting:
            return "Starting Microphone"
        case .recovering:
            return "Restarting Microphone"
        case .interrupted:
            return "Paused on Device"
        case .noInputAvailable:
            return "No Microphone Available"
        case .microphoneCoveredOrMuted:
            return "Microphone Covered or Muted"
        case .needsForeground:
            return "Open SkyMic on Device"
        }
    }

    public var detailText: String {
        switch self {
        case .starting:
            return "Your device is starting microphone capture. Output stays silent until audio arrives."
        case .recovering:
            return "Your device is restarting microphone capture. Output stays silent until audio arrives."
        case .interrupted(let detail):
            if let detail, !detail.isEmpty {
                return "Interrupted on your device (\(detail)). Audio resumes automatically when the interruption ends."
            }
            return "Microphone capture is paused on your device. Audio resumes automatically when it ends."
        case .noInputAvailable:
            return "No microphone input is available on your device. Audio resumes automatically when one is connected."
        case .microphoneCoveredOrMuted(let detail):
            if let detail, !detail.isEmpty {
                return "\(detail). Audio resumes automatically when uncovered."
            }
            return "Your device's cover is closed or its hardware microphone switch is muted."
        case .needsForeground:
            return "iOS paused background recording. Open SkyMic on your device to resume."
        }
    }

    public var unmuteDisabledReason: String {
        switch self {
        case .starting:
            return "Starting microphone on device"
        case .recovering:
            return "Restarting microphone on device"
        case .interrupted(let detail):
            if let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Paused on device (\(detail))"
            }
            return "Microphone is paused on device"
        case .noInputAvailable:
            return "No microphone available on device"
        case .microphoneCoveredOrMuted(let detail):
            if let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return detail
            }
            return "Microphone is covered or muted on device"
        case .needsForeground:
            return "Open SkyMic on device to resume"
        }
    }
}

/// Cause of an active link stall on the Mac receiver.
public enum StallCause: Equatable, Sendable {
    case missingAudio
    case missingControl

    public var title: String {
        switch self {
        case .missingAudio:
            return "Audio Stalled"
        case .missingControl:
            return "Connection Stalled"
        }
    }

    public func detailText(dropSecondsRemaining: Int?, recovering: Bool) -> String {
        let cause: String
        switch self {
        case .missingAudio:
            cause = "No audio packets have arrived from your device."
        case .missingControl:
            cause = "No status updates have arrived from your device."
        }
        if recovering {
            return "\(cause) Verifying a replacement connection."
        }
        if let seconds = dropSecondsRemaining, seconds > 0 {
            return "\(cause) Output is silent; closing in \(seconds) s if audio does not return."
        }
        return "\(cause) Output is silent while waiting for recovery."
    }
}

/// Primary receiver connection state.
public enum ReceiverConnectionStatus: Equatable, Sendable {
    case idle
    case answering
    case verifying
    case receiving(senderMuted: Bool)
    case paused(SenderPauseReason)
    case stalled(StallCause, dropSecondsRemaining: Int?)
}

/// Replacement link state while an existing active link is still held.
public enum ReplacementLinkStatus: Equatable, Sendable {
    case none
    case answering
    case verifying

    public var statusNote: String? {
        switch self {
        case .none:
            return nil
        case .answering:
            return "Preparing replacement connection…"
        case .verifying:
            return "Verifying replacement connection…"
        }
    }
}

/// Live audio and network quality telemetry for the active link.
public struct AudioLinkTelemetry: Equatable, Sendable {
    /// Output level in dBFS, typically in the range -60...0.
    public let levelDBFS: Double?
    /// Round-trip time in milliseconds.
    public let roundTripMs: Double?
    /// True when the displayed WebRTC round-trip reading's response count has not recently changed.
    public let roundTripStale: Bool
    /// Packet arrival jitter in milliseconds.
    public let jitterMs: Double?
    /// Packet loss percentage in the range 0...100.
    public let packetLossPercent: Double?

    public init(
        levelDBFS: Double? = nil,
        roundTripMs: Double? = nil,
        roundTripStale: Bool = false,
        jitterMs: Double? = nil,
        packetLossPercent: Double? = nil
    ) {
        self.levelDBFS = levelDBFS
        self.roundTripMs = roundTripMs
        self.roundTripStale = roundTripStale
        self.jitterMs = jitterMs
        self.packetLossPercent = packetLossPercent
    }

    public static let empty = AudioLinkTelemetry()

    /// Normalized level in 0...1 where -60 dBFS maps to 0 and 0 dBFS maps to 1.
    public var normalizedLevel: Double {
        guard let levelDBFS, levelDBFS.isFinite else { return 0 }
        let clamped = min(max(levelDBFS, -60.0), 0.0)
        return (clamped + 60.0) / 60.0
    }

    public var formattedLevelDBFS: String {
        guard let levelDBFS, levelDBFS.isFinite else { return "—" }
        if levelDBFS <= -60.0 {
            return "-∞ dBFS"
        }
        return String(format: "%.0f dBFS", levelDBFS.rounded())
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

    public var formattedJitter: String {
        guard let jitterMs, jitterMs.isFinite, jitterMs >= 0 else { return "—" }
        if jitterMs < 10.0 {
            return String(format: "%.1f ms", jitterMs)
        }
        return String(format: "%.0f ms", jitterMs.rounded())
    }

    public var formattedPacketLoss: String {
        guard let packetLossPercent, packetLossPercent.isFinite, packetLossPercent >= 0 else { return "—" }
        return String(format: "%.1f%%", min(packetLossPercent, 100.0))
    }

    public var isRoundTripElevated: Bool {
        guard let roundTripMs, roundTripMs.isFinite else { return false }
        return roundTripMs >= 200.0
    }

    public var isJitterElevated: Bool {
        guard let jitterMs, jitterMs.isFinite else { return false }
        return jitterMs >= 15.0
    }

    public var isPacketLossElevated: Bool {
        guard let packetLossPercent, packetLossPercent.isFinite else { return false }
        return packetLossPercent >= 2.0
    }
}

/// Microphone permission state needed before macOS opens BlackHole 2ch.
public enum MicrophonePermissionState: Equatable, Sendable {
    case needsExplanation
    case granted
    case denied
}

/// Pairing sheet state displaying the 12-symbol code and pasteable endpoint line.
public struct PairingSheetModel: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case active(endpoint: String, code: String, remainingSeconds: Int)
        case pendingConfirmation
        case succeeded(deviceName: String?)
        case expired
        case unavailable(String)
        case failed(String)
    }

    public let status: Status
    public let replacingDeviceName: String?
    public let copiedToClipboard: Bool

    public init(
        status: Status,
        replacingDeviceName: String? = nil,
        copiedToClipboard: Bool = false
    ) {
        self.status = status
        self.replacingDeviceName = replacingDeviceName
        self.copiedToClipboard = copiedToClipboard
    }

    public var pasteText: String? {
        guard case let .active(endpoint, code, _) = status else { return nil }
        return "\(endpoint) \(code)"
    }

    public var formattedRemainingTime: String? {
        guard case let .active(_, _, remainingSeconds) = status else { return nil }
        let clamped = max(0, remainingSeconds)
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// Explicit remote mute intent captured when a button/control press begins.
/// Never recomputes "the opposite" after press time.
public struct ExplicitMuteRequest: Equatable, Sendable {
    public let desiredMuted: Bool
    public let expectedLinkID: UUID?
    public let expectedMuteRevision: UInt64?

    public init(
        desiredMuted: Bool,
        expectedLinkID: UUID? = nil,
        expectedMuteRevision: UInt64? = nil
    ) {
        self.desiredMuted = desiredMuted
        self.expectedLinkID = expectedLinkID
        self.expectedMuteRevision = expectedMuteRevision
    }
}

/// Receiver-side view of remote mute availability, pending confirmation, uncertainty, and 3 s timeout error.
public struct RemoteMuteControlState: Equatable, Sendable {
    public let isMuted: Bool
    public let isMuteUnknown: Bool
    public let isPending: Bool
    public let pendingDesiredMuted: Bool?
    public let canToggle: Bool
    public let disabledReason: String?
    public let errorMessage: String?
    public let linkID: UUID?
    public let muteRevision: UInt64?

    public init(
        isMuted: Bool = false,
        isMuteUnknown: Bool = false,
        isPending: Bool = false,
        pendingDesiredMuted: Bool? = nil,
        canToggle: Bool = false,
        disabledReason: String? = nil,
        errorMessage: String? = nil,
        linkID: UUID? = nil,
        muteRevision: UInt64? = nil
    ) {
        self.isMuted = isMuted
        self.isMuteUnknown = isMuteUnknown
        self.isPending = isPending
        self.pendingDesiredMuted = pendingDesiredMuted
        self.canToggle = canToggle
        self.disabledReason = disabledReason
        self.errorMessage = errorMessage
        self.linkID = linkID
        self.muteRevision = muteRevision
    }

    /// Explicit boolean target shown by the mute button's label.
    /// When mute state is unknown, always offers explicit `Mute` (`true`), never `Unmute`.
    public var buttonTargetMuted: Bool {
        if isMuteUnknown {
            return true
        }
        return !isMuted
    }

    /// Explicit request snapshot captured at press begin and validated on `ReceiverEffectRunner`.
    public var explicitRequest: ExplicitMuteRequest {
        ExplicitMuteRequest(
            desiredMuted: buttonTargetMuted,
            expectedLinkID: linkID,
            expectedMuteRevision: muteRevision
        )
    }

    public static func defaultFor(
        asleep: Bool,
        connection: ReceiverConnectionStatus,
        output: OutputState = .running,
        outputDeviceName: String = "SkyMic",
        isMuted: Bool? = nil,
        isMuteUnknown: Bool = false,
        canRequestMute: Bool? = nil,
        canRequestUnmute: Bool? = nil,
        pending: ReceiverPendingMuteRequest? = nil,
        error: ReceiverMuteError? = nil,
        linkID: UUID? = nil,
        muteRevision: UInt64? = nil
    ) -> RemoteMuteControlState {
        let confirmedMuted: Bool
        if let isMuted {
            confirmedMuted = isMuted
        } else if case .receiving(let senderMuted) = connection {
            confirmedMuted = senderMuted
        } else {
            confirmedMuted = false
        }

        let targetIsMute = isMuteUnknown ? true : !confirmedMuted

        let baseEligible: Bool
        if let canRequestMute {
            baseEligible = canRequestMute
        } else if asleep {
            baseEligible = false
        } else {
            switch connection {
            case .receiving, .paused:
                baseEligible = true
            case .idle, .answering, .verifying, .stalled:
                baseEligible = false
            }
        }

        let pauseReason: SenderPauseReason?
        if case .paused(let reason) = connection {
            pauseReason = reason
        } else {
            pauseReason = nil
        }

        let outputUnavailable = (output != .running)
        let isOutputProblem: Bool
        switch output {
        case .deviceMissing, .failed:
            isOutputProblem = true
        case .stopped, .starting, .running:
            isOutputProblem = false
        }

        let eligible: Bool
        if !baseEligible {
            eligible = false
        } else if targetIsMute {
            // Mute stays available whenever the link can carry remote mute requests.
            eligible = true
        } else {
            let unmuteRuleOK = canRequestUnmute ?? true
            eligible = unmuteRuleOK && pauseReason == nil && !outputUnavailable
        }

        let disabledReason: String?
        if eligible {
            disabledReason = nil
        } else if !baseEligible {
            if asleep {
                disabledReason = "Unavailable while Mac is asleep"
            } else {
                switch connection {
                case .idle:
                    disabledReason = "No active connection to device"
                case .answering, .verifying:
                    disabledReason = "Connecting to device"
                case .stalled(.missingAudio, _):
                    disabledReason = "Unavailable while audio is stalled"
                case .stalled(.missingControl, _):
                    disabledReason = "Unavailable while connection is stalled"
                case .receiving, .paused:
                    disabledReason = "Verifying connection to device"
                }
            }
        } else if isOutputProblem {
            disabledReason = "\(outputDeviceName) output is not available"
        } else if let pauseReason {
            disabledReason = pauseReason.unmuteDisabledReason
        } else if output == .starting {
            disabledReason = "Starting \(outputDeviceName) output"
        } else if output == .stopped {
            disabledReason = "\(outputDeviceName) output is not ready"
        } else {
            disabledReason = "Cannot unmute right now"
        }

        return RemoteMuteControlState(
            isMuted: confirmedMuted,
            isMuteUnknown: isMuteUnknown,
            isPending: pending != nil,
            pendingDesiredMuted: pending?.desiredMuted,
            canToggle: eligible,
            disabledReason: disabledReason,
            errorMessage: error?.displayText,
            linkID: linkID,
            muteRevision: muteRevision
        )
    }
}

/// Plain immutable model read by all Mac views.
public struct MacReceiverModel: Equatable, Sendable {
    public static let audioOverloadedPlugInThreshold = 200
    public static let audioOverloadedStatusLine = "macOS audio is overloaded. Restart your Mac."

    public static func isAudioOverloaded(plugInCount: Int?) -> Bool {
        guard let plugInCount else { return false }
        return plugInCount >= audioOverloadedPlugInThreshold
    }

    public let asleep: Bool
    public let listener: ListenerState
    public let output: OutputState
    public let outputDeviceName: String
    public let connection: ReceiverConnectionStatus
    public let replacement: ReplacementLinkStatus
    /// True when the active link's control channel is delayed while audio playout continues.
    public let controlDelayed: Bool
    /// True when mute state cannot be trusted.
    public let muteStateUnknown: Bool
    /// True when a peer session `Hello` was refused due to protocol version mismatch.
    public let versionMismatch: Bool
    public let pairedDevice: PairedDeviceSummary?
    public let telemetry: AudioLinkTelemetry
    public let microphonePermission: MicrophonePermissionState
    public let boundaryViolations: Int
    public let statusMessage: String?
    public let credentialErrorMessage: String?
    public let audioOverloaded: Bool
    public let routeRestartNotice: String?
    public let launchAtLogin: Bool
    public let showIsland: Bool
    public let muteControl: RemoteMuteControlState
    public let pairingSheet: PairingSheetModel?

    public init(
        asleep: Bool = false,
        listener: ListenerState = .stopped,
        output: OutputState = .stopped,
        outputDeviceName: String = "SkyMic",
        connection: ReceiverConnectionStatus = .idle,
        replacement: ReplacementLinkStatus = .none,
        controlDelayed: Bool = false,
        muteStateUnknown: Bool? = nil,
        versionMismatch: Bool = false,
        pairedDevice: PairedDeviceSummary? = nil,
        telemetry: AudioLinkTelemetry = .empty,
        microphonePermission: MicrophonePermissionState = .granted,
        boundaryViolations: Int = 0,
        statusMessage: String? = nil,
        credentialErrorMessage: String? = nil,
        audioOverloaded: Bool = false,
        routeRestartNotice: String? = nil,
        launchAtLogin: Bool = true,
        showIsland: Bool = true,
        muteControl: RemoteMuteControlState? = nil,
        pairingSheet: PairingSheetModel? = nil
    ) {
        self.asleep = asleep
        self.listener = listener
        self.output = output
        self.outputDeviceName = outputDeviceName
        self.connection = connection
        self.replacement = replacement
        self.controlDelayed = controlDelayed
        let isActiveMediaConnection: Bool
        switch connection {
        case .receiving, .paused:
            isActiveMediaConnection = !asleep
        default:
            isActiveMediaConnection = false
        }
        let resolvedMuteUnknown = muteStateUnknown ?? (isActiveMediaConnection && controlDelayed)
        self.muteStateUnknown = resolvedMuteUnknown
        self.versionMismatch = versionMismatch
        self.pairedDevice = pairedDevice
        self.telemetry = telemetry
        self.microphonePermission = microphonePermission
        self.boundaryViolations = boundaryViolations
        self.statusMessage = statusMessage
        self.credentialErrorMessage = credentialErrorMessage
        self.audioOverloaded = audioOverloaded
        self.routeRestartNotice = routeRestartNotice
        self.launchAtLogin = launchAtLogin
        self.showIsland = showIsland
        self.muteControl = muteControl ?? RemoteMuteControlState.defaultFor(
            asleep: asleep,
            connection: connection,
            output: output,
            outputDeviceName: outputDeviceName,
            isMuteUnknown: resolvedMuteUnknown
        )
        self.pairingSheet = pairingSheet
    }

    /// Maps a live `MicLinkCore.ReceiverMachine` (including late-control handling delayed-control state,
    /// authoritative stall cause, and remote mute / Mute unknown state) into the view model
    /// without keeping any secret key material.
    public static func from(
        receiver: ReceiverMachine,
        pairedDevice: PairedDeviceSummary?,
        telemetry: AudioLinkTelemetry,
        microphonePermission: MicrophonePermissionState,
        launchAtLogin: Bool,
        showIsland: Bool = true,
        pairingSheet: PairingSheetModel? = nil,
        credentialErrorMessage: String? = nil,
        outputDeviceName: String = "SkyMic",
        audioOverloaded: Bool = false,
        routeRestartNotice: String? = nil,
        nowMs: UInt64 = 0,
        muteStateUnknownOverride: Bool? = nil,
        versionMismatch: Bool = false
    ) -> MacReceiverModel {
        let machineMuteUnknown = nowMs > 0
            ? receiver.isMuteStateUnknown(at: nowMs)
            : receiver.isMuteStateUnknown
        return from(
            machineState: receiver.state,
            pairedDevice: pairedDevice,
            telemetry: telemetry,
            microphonePermission: microphonePermission,
            launchAtLogin: launchAtLogin,
            showIsland: showIsland,
            pairingSheet: pairingSheet,
            credentialErrorMessage: credentialErrorMessage,
            outputDeviceName: outputDeviceName,
            audioOverloaded: audioOverloaded,
            routeRestartNotice: routeRestartNotice,
            nowMs: nowMs,
            controlDelayed: receiver.isControlDelayed,
            muteStateUnknown: (muteStateUnknownOverride ?? false) || machineMuteUnknown,
            versionMismatch: versionMismatch,
            stallCause: receiver.activeStallCause,
            canRequestMute: receiver.canRequestMute,
            canRequestUnmute: receiver.canRequestUnmute,
            pendingMuteRequest: receiver.pendingMuteRequest,
            muteError: receiver.lastMuteError
        )
    }

    /// Maps a `MicLinkCore.MachineState` snapshot into the view model without keeping any secret key material.
    public static func from(
        machineState: MachineState,
        pairedDevice: PairedDeviceSummary?,
        telemetry: AudioLinkTelemetry,
        microphonePermission: MicrophonePermissionState,
        launchAtLogin: Bool,
        showIsland: Bool = true,
        pairingSheet: PairingSheetModel? = nil,
        credentialErrorMessage: String? = nil,
        outputDeviceName: String = "SkyMic",
        audioOverloaded: Bool = false,
        routeRestartNotice: String? = nil,
        nowMs: UInt64 = 0,
        controlDelayed: Bool = false,
        muteStateUnknown: Bool = false,
        versionMismatch: Bool = false,
        stallCause: ReceiverStallCause? = nil,
        canRequestMute: Bool? = nil,
        canRequestUnmute: Bool? = nil,
        pendingMuteRequest: ReceiverPendingMuteRequest? = nil,
        muteError: ReceiverMuteError? = nil
    ) -> MacReceiverModel {
        let connection: ReceiverConnectionStatus
        let replacement: ReplacementLinkStatus

        if let active = machineState.active {
            switch active.phase {
            case .receiving:
                connection = .receiving(senderMuted: active.muted)
            case .paused:
                let reason = SenderPauseReason(captureStateName: active.capture) ?? .interrupted(nil)
                connection = .paused(reason)
            case .stalled:
                // Use the receiver's authoritative stall cause rather than
                // inferring missing control from snapshot age (a running link can legitimately have an
                // old snapshot and subsequently stall because audio stopped).
                let cause: StallCause
                if let stallCause {
                    switch stallCause {
                    case .missingAudio:
                        cause = .missingAudio
                    case .missingControl:
                        cause = .missingControl
                    }
                } else if active.capture == CaptureStateWireName.name(for: .running) {
                    cause = .missingAudio
                } else {
                    cause = .missingControl
                }
                let dropRemaining: Int? = machineState.alarms
                    .first(where: { $0.kind == .drop && $0.link == active.id })
                    .map { alarm in
                        guard alarm.dueMs > nowMs else { return 0 }
                        return Int(((alarm.dueMs - nowMs) + 999) / 1_000)
                    }
                connection = .stalled(cause, dropSecondsRemaining: dropRemaining)
            case .verifying:
                connection = .verifying
            case .opening, .creating, .preparing, .negotiating, .applying, .answering:
                connection = .answering
            }

            if let staged = machineState.staged {
                switch staged.phase {
                case .verifying:
                    replacement = .verifying
                default:
                    replacement = .answering
                }
            } else {
                replacement = .none
            }
        } else if let staged = machineState.staged {
            replacement = .none
            switch staged.phase {
            case .verifying:
                connection = .verifying
            default:
                connection = .answering
            }
        } else {
            connection = .idle
            replacement = .none
        }

        let effectiveControlDelayed = !machineState.asleep && machineState.active != nil && controlDelayed
        let isReceivingOrPaused: Bool
        switch connection {
        case .receiving, .paused:
            isReceivingOrPaused = !machineState.asleep && machineState.active != nil
        default:
            isReceivingOrPaused = false
        }
        let effectiveMuteUnknown = isReceivingOrPaused && (muteStateUnknown || effectiveControlDelayed)

        let effectiveTelemetry: AudioLinkTelemetry
        switch connection {
        case .idle, .answering:
            effectiveTelemetry = .empty
        case .verifying:
            effectiveTelemetry = AudioLinkTelemetry(
                levelDBFS: nil,
                roundTripMs: telemetry.roundTripMs,
                roundTripStale: telemetry.roundTripStale,
                jitterMs: telemetry.jitterMs,
                packetLossPercent: telemetry.packetLossPercent
            )
        case .receiving(senderMuted: false):
            effectiveTelemetry = telemetry
        case .receiving(senderMuted: true):
            if effectiveMuteUnknown {
                effectiveTelemetry = telemetry
            } else {
                effectiveTelemetry = AudioLinkTelemetry(
                    levelDBFS: nil,
                    roundTripMs: telemetry.roundTripMs,
                    roundTripStale: telemetry.roundTripStale,
                    jitterMs: telemetry.jitterMs,
                    packetLossPercent: telemetry.packetLossPercent
                )
            }
        case .paused, .stalled:
            effectiveTelemetry = AudioLinkTelemetry(
                levelDBFS: nil,
                roundTripMs: telemetry.roundTripMs,
                roundTripStale: telemetry.roundTripStale,
                jitterMs: telemetry.jitterMs,
                packetLossPercent: telemetry.packetLossPercent
            )
        }

        let activeMuted = machineState.active?.muted ?? false
        let activeLinkID = machineState.active?.id
        let activeMuteRev = machineState.active?.muteRevision
        let effectiveMuteControl = RemoteMuteControlState.defaultFor(
            asleep: machineState.asleep,
            connection: connection,
            output: machineState.output,
            outputDeviceName: outputDeviceName,
            isMuted: activeMuted,
            isMuteUnknown: effectiveMuteUnknown,
            canRequestMute: canRequestMute,
            canRequestUnmute: canRequestUnmute,
            pending: pendingMuteRequest,
            error: muteError,
            linkID: activeLinkID,
            muteRevision: activeMuteRev
        )

        return MacReceiverModel(
            asleep: machineState.asleep,
            listener: machineState.listener,
            output: machineState.output,
            outputDeviceName: outputDeviceName,
            connection: connection,
            replacement: replacement,
            controlDelayed: effectiveControlDelayed,
            muteStateUnknown: effectiveMuteUnknown,
            versionMismatch: !machineState.asleep && versionMismatch,
            pairedDevice: pairedDevice,
            telemetry: effectiveTelemetry,
            microphonePermission: microphonePermission,
            boundaryViolations: machineState.violations,
            statusMessage: machineState.message,
            credentialErrorMessage: credentialErrorMessage,
            audioOverloaded: audioOverloaded,
            routeRestartNotice: routeRestartNotice,
            launchAtLogin: launchAtLogin,
            showIsland: showIsland,
            muteControl: effectiveMuteControl,
            pairingSheet: pairingSheet
        )
    }

    // MARK: - Derived UI State

    public var hasCommittedLink: Bool {
        switch connection {
        case .verifying, .receiving, .paused, .stalled:
            return true
        case .idle, .answering:
            return false
        }
    }

    public var isListenerProblem: Bool {
        switch listener {
        case .unavailable, .portInUse:
            return true
        case .stopped, .listening:
            return false
        }
    }

    public var isOutputProblem: Bool {
        switch output {
        case .deviceMissing, .failed:
            return true
        case .stopped, .starting, .running:
            return false
        }
    }

    public var iconState: MenuBarIconState {
        if asleep {
            return .asleep
        }
        if isListenerProblem || isOutputProblem || microphonePermission != .granted {
            return .attention
        }
        if (boundaryViolations > 0 || versionMismatch) && connection == .idle {
            return .attention
        }
        if muteStateUnknown {
            switch connection {
            case .receiving, .paused:
                return .muteUnknown
            default:
                break
            }
        }
        switch connection {
        case .receiving(senderMuted: false):
            return .receiving
        case .receiving(senderMuted: true):
            return .senderMuted
        case .paused:
            return .paused
        case .stalled:
            return .stalled
        case .answering, .verifying:
            return .connecting
        case .idle:
            return pairedDevice == nil ? .unpaired : .waiting
        }
    }

    public var connectionStateTitle: String {
        if asleep {
            return "Asleep"
        }
        switch listener {
        case .unavailable:
            return "Tailscale Unavailable"
        case .portInUse(let port):
            return "Port \(port) In Use"
        case .stopped, .listening:
            break
        }
        switch output {
        case .deviceMissing:
            return "\(outputDeviceName) Not Found"
        case .failed:
            return "Audio Output Error"
        case .stopped, .starting, .running:
            break
        }
        if microphonePermission != .granted {
            return "Permission Needed"
        }
        if muteStateUnknown {
            switch connection {
            case .receiving, .paused:
                return "Mute unknown"
            default:
                break
            }
        }
        switch connection {
        case .receiving(senderMuted: false):
            return "Receiving Audio"
        case .receiving(senderMuted: true):
            return "Muted on Device"
        case .paused(let reason):
            return reason.headline
        case .stalled(let cause, _):
            return cause.title
        case .verifying:
            return "Verifying Connection"
        case .answering:
            return "Connecting…"
        case .idle:
            if versionMismatch {
                return "Update SkyMic"
            }
            if boundaryViolations > 0 {
                return "Connection Blocked"
            }
            if case .stopped = listener {
                return "Starting Listener…"
            }
            return pairedDevice == nil ? "Not Paired" : "Waiting for Device"
        }
    }

    public var statusBadgeText: String {
        if asleep {
            return "Asleep"
        }
        if isListenerProblem || isOutputProblem || microphonePermission != .granted {
            return "Attention"
        }
        if muteStateUnknown {
            switch connection {
            case .receiving, .paused:
                return "Mute unknown"
            default:
                break
            }
        }
        switch connection {
        case .receiving(senderMuted: false):
            return controlDelayed ? "Impaired" : "Live"
        case .receiving(senderMuted: true):
            return "Muted"
        case .paused:
            return "Paused"
        case .stalled:
            return "Stalled"
        case .answering, .verifying:
            return "Connecting"
        case .idle:
            if versionMismatch {
                return "Update"
            }
            if boundaryViolations > 0 {
                return "Blocked"
            }
            if case .stopped = listener {
                return "Starting"
            }
            return pairedDevice == nil ? "Setup" : "Idle"
        }
    }

    public var statusTone: StatusTone {
        if asleep {
            return .neutral
        }
        if isListenerProblem || isOutputProblem {
            return .critical
        }
        if microphonePermission != .granted {
            return .warning
        }
        if muteStateUnknown {
            switch connection {
            case .receiving, .paused:
                return .caution
            default:
                break
            }
        }
        switch connection {
        case .receiving(senderMuted: false):
            return controlDelayed ? .caution : .live
        case .receiving(senderMuted: true):
            return .caution
        case .paused:
            return .caution
        case .stalled:
            return .warning
        case .answering, .verifying:
            return .active
        case .idle:
            if versionMismatch || boundaryViolations > 0 {
                return .critical
            }
            return .neutral
        }
    }

    public var menuBarAccessibilityLabel: String {
        if iconState == .receiving {
            return "SkyMic: Receiving audio into \(outputDeviceName)"
        }
        return iconState.accessibilityLabel
    }

    public var connectionStateSubtitle: String? {
        if asleep {
            return "Listener and audio output are stopped while this Mac is asleep."
        }
        if audioOverloaded {
            return Self.audioOverloadedStatusLine
        }
        if isListenerProblem {
            return nil
        }
        if isOutputProblem {
            if hasCommittedLink {
                return "Connected to your device, but audio is discarded until \(outputDeviceName) is available."
            }
            return nil
        }
        if microphonePermission != .granted {
            return nil
        }
        if muteStateUnknown {
            switch connection {
            case .receiving, .paused:
                if controlDelayed {
                    return "Status updates from your device are delayed. Waves show real audio arriving."
                }
                if muteControl.errorMessage != nil {
                    return "Mute state could not be confirmed from device. Waves show real audio arriving."
                }
                return "Audio is arriving while device last reported muted. Waves show real audio arriving."
            default:
                break
            }
        }
        switch connection {
        case .receiving(senderMuted: false):
            if let note = replacement.statusNote {
                return note
            }
            if controlDelayed {
                return "Playing into \(outputDeviceName). Status updates from your device are delayed."
            }
            return "Playing into \(outputDeviceName)."
        case .receiving(senderMuted: true):
            if controlDelayed {
                return "Connection is active, but status updates from your device are delayed. Your device's microphone is muted."
            }
            return "Connection is active. Your device's microphone is muted."
        case .paused(let reason):
            return reason.detailText
        case .stalled(let cause, let dropSeconds):
            return cause.detailText(
                dropSecondsRemaining: dropSeconds,
                recovering: replacement != .none
            )
        case .verifying:
            return "Checking Tailscale route and waiting for first audio packets."
        case .answering:
            return "Negotiating encrypted media link with your paired device."
        case .idle:
            if versionMismatch {
                return "Update SkyMic on both devices"
            }
            if boundaryViolations > 0 {
                return nil
            }
            if case .stopped = listener {
                return "Checking Tailscale identity and opening listener."
            }
            if pairedDevice == nil {
                return "Pair your iPad or iPhone to send microphone audio to \(outputDeviceName)."
            }
            return "Start SkyMic on your paired device to begin sending audio."
        }
    }

    public var outputStatusLabel: String {
        if asleep {
            return "Stopped"
        }
        switch output {
        case .stopped:
            return "Standby"
        case .starting:
            return "Starting…"
        case .running:
            return "Active"
        case .deviceMissing:
            return "Not Found"
        case .failed:
            return "Error"
        }
    }

    public var outputTone: StatusTone {
        if asleep {
            return .neutral
        }
        switch output {
        case .stopped:
            return .neutral
        case .starting:
            return .active
        case .running:
            return .live
        case .deviceMissing, .failed:
            return .critical
        }
    }

    public var listenerSummaryText: String {
        if asleep {
            return "Stopped"
        }
        switch listener {
        case .stopped:
            return "Starting…"
        case .listening(let address, _, let port):
            return "\(address):\(port)"
        case .unavailable:
            return "Unavailable"
        case .portInUse(let port):
            return "Port \(port) in use"
        }
    }

    public var listenerTone: StatusTone {
        if asleep {
            return .neutral
        }
        switch listener {
        case .stopped:
            return .neutral
        case .listening:
            return .live
        case .unavailable, .portInUse:
            return .critical
        }
    }

    /// True when the audio level meter should actively display signal level.
    public var showsLiveAudioLevel: Bool {
        guard !asleep, !isOutputProblem else { return false }
        switch connection {
        case .receiving(senderMuted: false):
            return telemetry.levelDBFS != nil
        case .receiving(senderMuted: true):
            return muteStateUnknown && telemetry.levelDBFS != nil
        default:
            return false
        }
    }

    public var canStartPairing: Bool {
        !asleep && listenerEndpointText != nil
    }

    public var listenerEndpointText: String? {
        guard case let .listening(address, _, port) = listener else { return nil }
        return "\(address):\(port)"
    }

    public var versionMismatchNotice: String? {
        guard versionMismatch else { return nil }
        return "Update SkyMic on both devices"
    }

    public var boundaryViolationNotice: String? {
        guard boundaryViolations > 0 else { return nil }
        if boundaryViolations == 1 {
            return "SkyMic closed the connection because it was no longer running over Tailscale."
        }
        return "SkyMic closed \(boundaryViolations) connections because they were no longer running over Tailscale."
    }
}

/// Plain user-facing copy for in-app macOS uninstallation.
public enum MacUninstallerCopy {
    public static let menuItemTitle = "Uninstall SkyMic…"
    public static let confirmTitle = "Uninstall SkyMic?"
    public static let confirmMessage =
        "This removes the SkyMic app and its audio driver. macOS asks for your password. Sound stops for a few seconds."
    public static let confirmUninstallButton = "Uninstall"
    public static let confirmCancelButton = "Cancel"
    public static let errorTitle = "Could Not Start Uninstaller"
}

/// Action callbacks wired by the host entry point (no networking or audio code in views).
public struct MacReceiverActions: Sendable {
    public var onOpenPairing: @MainActor () -> Void
    public var onRemovePairedDevice: @MainActor () -> Void
    public var onCopyPairingText: @MainActor (String) -> Void
    public var onRegeneratePairingCode: @MainActor () -> Void
    public var onClosePairingSheet: @MainActor () -> Void
    public var onRequestMicrophoneAccess: @MainActor () -> Void
    public var onDismissPermissionPrompt: @MainActor () -> Void
    public var onOpenMicrophoneSettings: @MainActor () -> Void
    public var onToggleLaunchAtLogin: @MainActor (Bool) -> Void
    public var onToggleShowIsland: @MainActor (Bool) -> Void
    public var onRequestMute: @MainActor (ExplicitMuteRequest) -> Void
    public var onRetryCredentialLoad: @MainActor () -> Void
    public var onOpenDiagnostics: (@MainActor () -> Void)?
    public var onOpenAbout: (@MainActor () -> Void)?
    public var onUninstall: (@MainActor () -> Void)?
    public var onQuit: @MainActor () -> Void

    public init(
        onOpenPairing: @escaping @MainActor () -> Void = {},
        onRemovePairedDevice: @escaping @MainActor () -> Void = {},
        onCopyPairingText: @escaping @MainActor (String) -> Void = { _ in },
        onRegeneratePairingCode: @escaping @MainActor () -> Void = {},
        onClosePairingSheet: @escaping @MainActor () -> Void = {},
        onRequestMicrophoneAccess: @escaping @MainActor () -> Void = {},
        onDismissPermissionPrompt: @escaping @MainActor () -> Void = {},
        onOpenMicrophoneSettings: @escaping @MainActor () -> Void = {},
        onToggleLaunchAtLogin: @escaping @MainActor (Bool) -> Void = { _ in },
        onToggleShowIsland: @escaping @MainActor (Bool) -> Void = { _ in },
        onRequestMute: @escaping @MainActor (ExplicitMuteRequest) -> Void = { _ in },
        onRetryCredentialLoad: @escaping @MainActor () -> Void = {},
        onOpenDiagnostics: (@MainActor () -> Void)? = nil,
        onOpenAbout: (@MainActor () -> Void)? = nil,
        onUninstall: (@MainActor () -> Void)? = nil,
        onQuit: @escaping @MainActor () -> Void = {}
    ) {
        self.onOpenPairing = onOpenPairing
        self.onRemovePairedDevice = onRemovePairedDevice
        self.onCopyPairingText = onCopyPairingText
        self.onRegeneratePairingCode = onRegeneratePairingCode
        self.onClosePairingSheet = onClosePairingSheet
        self.onRequestMicrophoneAccess = onRequestMicrophoneAccess
        self.onDismissPermissionPrompt = onDismissPermissionPrompt
        self.onOpenMicrophoneSettings = onOpenMicrophoneSettings
        self.onToggleLaunchAtLogin = onToggleLaunchAtLogin
        self.onToggleShowIsland = onToggleShowIsland
        self.onRequestMute = onRequestMute
        self.onRetryCredentialLoad = onRetryCredentialLoad
        self.onOpenDiagnostics = onOpenDiagnostics
        self.onOpenAbout = onOpenAbout
        self.onUninstall = onUninstall
        self.onQuit = onQuit
    }

    public static let noop = MacReceiverActions()
}
