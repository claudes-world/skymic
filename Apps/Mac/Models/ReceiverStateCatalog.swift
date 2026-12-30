// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import MicLinkCore

/// Catalog of receiver states covering every receiver condition,
/// pairing sheet states, and microphone access prompts.
public enum ReceiverStateCatalog: Sendable {
    public static let defaultAddress = "100.100.42.8"
    public static let defaultPort: UInt16 = Timing.defaultPort
    public static let defaultEndpoint = "\(defaultAddress):\(defaultPort)"
    public static let defaultListener = ListenerState.listening(
        address: defaultAddress,
        index: 12,
        port: defaultPort
    )

    public static let pairedDeviceRevision = UUID(uuidString: "A6E4E2D1-68B3-4F2A-9D5E-1C4A7F20B811")!

    public static let pairedDevice = PairedDeviceSummary(
        revision: pairedDeviceRevision,
        name: "iPad Pro",
        remoteAddress: "100.100.42.19",
        hasPendingReplacement: false
    )

    public static let pairedDeviceIdle = PairedDeviceSummary(
        revision: pairedDeviceRevision,
        name: "iPad Pro",
        remoteAddress: nil,
        hasPendingReplacement: false
    )

    public static let primaryPairingCode = "7K4M-9P2Q-XW3N"
    public static let alternatePairingCode = "3H8V-2N6R-Y4C9"

    // MARK: - Receiver States

    public static let startingUp = MacReceiverModel(
        asleep: false,
        listener: .stopped,
        output: .stopped,
        connection: .idle,
        pairedDevice: pairedDeviceIdle,
        telemetry: .empty
    )

    public static let unpaired = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .stopped,
        connection: .idle,
        pairedDevice: nil,
        telemetry: .empty,
        launchAtLogin: false
    )

    public static let waitingForDevice = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .stopped,
        connection: .idle,
        pairedDevice: pairedDeviceIdle,
        telemetry: .empty
    )

    public static let connectingAnswering = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .stopped,
        connection: .answering,
        pairedDevice: pairedDevice,
        telemetry: .empty
    )

    public static let connectingVerifying = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .starting,
        connection: .verifying,
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 31.0,
            jitterMs: nil,
            packetLossPercent: nil
        )
    )

    public static let receivingLive = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .receiving(senderMuted: false),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: -18.0,
            roundTripMs: 28.0,
            jitterMs: 4.2,
            packetLossPercent: 0.0
        )
    )

    public static let receivingImpairedPath = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .receiving(senderMuted: false),
        controlDelayed: true,
        muteStateUnknown: true,
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: -21.0,
            roundTripMs: 248.0,
            jitterMs: 11.5,
            packetLossPercent: 4.8
        )
    )

    public static let receivingMuteUnknown = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .receiving(senderMuted: true),
        controlDelayed: false,
        muteStateUnknown: true,
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: -19.0,
            roundTripMs: 32.0,
            jitterMs: 4.1,
            packetLossPercent: 0.0
        ),
        muteControl: RemoteMuteControlState(
            isMuted: true,
            isMuteUnknown: true,
            isPending: false,
            pendingDesiredMuted: nil,
            canToggle: true,
            disabledReason: nil,
            errorMessage: ReceiverMuteError.timedOut(desiredMuted: false).displayText
        )
    )

    public static let receivingSenderMuted = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .receiving(senderMuted: true),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 29.0,
            jitterMs: 3.8,
            packetLossPercent: 0.0
        )
    )

    public static let receivingWithReplacement = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .receiving(senderMuted: false),
        replacement: .verifying,
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: -16.0,
            roundTripMs: 34.0,
            jitterMs: 5.1,
            packetLossPercent: 0.2
        )
    )

    public static let pausedInterrupted = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .paused(.interrupted("Phone call")),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 30.0,
            jitterMs: 4.0,
            packetLossPercent: 0.0
        )
    )

    public static let pausedNeedsForeground = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .paused(.needsForeground),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 32.0,
            jitterMs: 4.4,
            packetLossPercent: 0.0
        )
    )

    public static let pausedMicrophoneCovered = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .paused(.microphoneCoveredOrMuted("Smart Folio cover closed")),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 29.0,
            jitterMs: 3.9,
            packetLossPercent: 0.0
        )
    )

    public static let pausedNoInput = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .paused(.noInputAvailable),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 31.0,
            jitterMs: 4.1,
            packetLossPercent: 0.0
        )
    )

    public static let pausedStarting = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .paused(.starting),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 28.0,
            jitterMs: 3.6,
            packetLossPercent: 0.0
        )
    )

    public static let pausedRecovering = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .paused(.recovering),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 29.0,
            jitterMs: 3.8,
            packetLossPercent: 0.0
        )
    )

    public static let stalledMissingAudio = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .stalled(.missingAudio, dropSecondsRemaining: 48),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 265.0,
            jitterMs: 18.0,
            packetLossPercent: 12.4
        )
    )

    public static let stalledMissingControl = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .stalled(.missingControl, dropSecondsRemaining: 35),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 310.0,
            jitterMs: 24.0,
            packetLossPercent: 19.0
        )
    )

    public static let stalledRecovering = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .running,
        connection: .stalled(.missingAudio, dropSecondsRemaining: 52),
        replacement: .verifying,
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 240.0,
            jitterMs: 16.0,
            packetLossPercent: 9.5
        )
    )

    public static let tailscaleUnavailable = MacReceiverModel(
        asleep: false,
        listener: .unavailable("Tailscale is not connected on this Mac."),
        output: .stopped,
        connection: .idle,
        pairedDevice: pairedDeviceIdle,
        telemetry: .empty
    )

    public static let portInUse = MacReceiverModel(
        asleep: false,
        listener: .portInUse(defaultPort),
        output: .stopped,
        connection: .idle,
        pairedDevice: pairedDeviceIdle,
        telemetry: .empty
    )

    public static let blackHoleMissing = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .deviceMissing,
        connection: .receiving(senderMuted: false),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 27.0,
            jitterMs: 3.9,
            packetLossPercent: 0.0
        )
    )

    public static let outputFailed = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .failed("Could not start SkyMic output unit. Retrying automatically."),
        connection: .receiving(senderMuted: false),
        pairedDevice: pairedDevice,
        telemetry: AudioLinkTelemetry(
            levelDBFS: nil,
            roundTripMs: 28.0,
            jitterMs: 4.3,
            packetLossPercent: 0.0
        )
    )

    public static let boundaryViolation = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .stopped,
        connection: .idle,
        pairedDevice: pairedDeviceIdle,
        telemetry: .empty,
        boundaryViolations: 1,
        statusMessage: nil
    )

    public static let asleep = MacReceiverModel(
        asleep: true,
        listener: .stopped,
        output: .stopped,
        connection: .idle,
        pairedDevice: pairedDeviceIdle,
        telemetry: .empty
    )

    public static let microphonePermissionNeeded = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .stopped,
        connection: .idle,
        pairedDevice: pairedDeviceIdle,
        telemetry: .empty,
        microphonePermission: .needsExplanation
    )

    public static let microphonePermissionDenied = MacReceiverModel(
        asleep: false,
        listener: defaultListener,
        output: .stopped,
        connection: .idle,
        pairedDevice: pairedDeviceIdle,
        telemetry: .empty,
        microphonePermission: .denied
    )

    // MARK: - Pairing Sheet Presets

    public static let pairingActive = PairingSheetModel(
        status: .active(
            endpoint: defaultEndpoint,
            code: primaryPairingCode,
            remainingSeconds: 582
        ),
        replacingDeviceName: nil,
        copiedToClipboard: false
    )

    public static let pairingReplacingDevice = PairingSheetModel(
        status: .active(
            endpoint: defaultEndpoint,
            code: alternatePairingCode,
            remainingSeconds: 540
        ),
        replacingDeviceName: pairedDevice.name,
        copiedToClipboard: true
    )

    public static let pairingExpired = PairingSheetModel(
        status: .expired,
        replacingDeviceName: nil,
        copiedToClipboard: false
    )

    public static let pairingUnavailable = PairingSheetModel(
        status: .unavailable("Connect Tailscale on this Mac before generating a pairing code."),
        replacingDeviceName: nil,
        copiedToClipboard: false
    )

    public static let pairingSucceeded = PairingSheetModel(
        status: .succeeded(deviceName: pairedDevice.name),
        replacingDeviceName: nil,
        copiedToClipboard: false
    )

    /// Ordered catalog of every receiver popover state for visual inspection and rendering.
    public struct NamedPopoverState: Equatable, Sendable {
        public let slug: String
        public let model: MacReceiverModel

        public init(slug: String, model: MacReceiverModel) {
            self.slug = slug
            self.model = model
        }
    }

    public static let allPopoverStates: [NamedPopoverState] = [
        NamedPopoverState(slug: "02-starting-up", model: startingUp),
        NamedPopoverState(slug: "03-idle-unpaired", model: unpaired),
        NamedPopoverState(slug: "04-idle-waiting", model: waitingForDevice),
        NamedPopoverState(slug: "05-connecting-answering", model: connectingAnswering),
        NamedPopoverState(slug: "06-connecting-verifying", model: connectingVerifying),
        NamedPopoverState(slug: "07-receiving-live", model: receivingLive),
        NamedPopoverState(slug: "08-receiving-impaired", model: receivingImpairedPath),
        NamedPopoverState(slug: "08b-receiving-mute-unknown", model: receivingMuteUnknown),
        NamedPopoverState(slug: "09-receiving-sender-muted", model: receivingSenderMuted),
        NamedPopoverState(slug: "10-receiving-switching", model: receivingWithReplacement),
        NamedPopoverState(slug: "11-paused-interrupted", model: pausedInterrupted),
        NamedPopoverState(slug: "12-paused-needs-foreground", model: pausedNeedsForeground),
        NamedPopoverState(slug: "13-paused-covered", model: pausedMicrophoneCovered),
        NamedPopoverState(slug: "14-paused-no-input", model: pausedNoInput),
        NamedPopoverState(slug: "15-paused-starting", model: pausedStarting),
        NamedPopoverState(slug: "16-stalled-missing-audio", model: stalledMissingAudio),
        NamedPopoverState(slug: "17-stalled-missing-control", model: stalledMissingControl),
        NamedPopoverState(slug: "18-stalled-recovering", model: stalledRecovering),
        NamedPopoverState(slug: "19-listener-tailscale-unavailable", model: tailscaleUnavailable),
        NamedPopoverState(slug: "20-listener-port-in-use", model: portInUse),
        NamedPopoverState(slug: "21-output-blackhole-missing", model: blackHoleMissing),
        NamedPopoverState(slug: "22-output-failed", model: outputFailed),
        NamedPopoverState(slug: "23-boundary-violation", model: boundaryViolation),
        NamedPopoverState(slug: "24-asleep", model: asleep),
        NamedPopoverState(slug: "25-permission-popover", model: microphonePermissionNeeded),
        NamedPopoverState(slug: "26-permission-denied", model: microphonePermissionDenied),
    ]
}
