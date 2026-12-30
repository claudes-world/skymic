// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

/// Immutable mute/unmute request captured from the rendered button at press time (or activation
/// time for press-less VoiceOver/keyboard activation).
public struct MuteButtonRequest: Equatable, Sendable {
    public let targetMuted: Bool
    public let captureEpoch: UInt64
    public let muteOrder: UInt64
    public let wasRunning: Bool

    public init(
        targetMuted: Bool,
        captureEpoch: UInt64 = 0,
        muteOrder: UInt64 = 0,
        wasRunning: Bool = false
    ) {
        self.targetMuted = targetMuted
        self.captureEpoch = captureEpoch
        self.muteOrder = muteOrder
        self.wasRunning = wasRunning
    }
}

/// User interaction callbacks for the linked iPad/iPhone main screen.
public struct LinkedSenderActions: Sendable {
    public var onStart: @MainActor @Sendable () -> Void
    public var onStop: @MainActor @Sendable () -> Void
    /// Explicit mute/unmute request captured with its rendered epoch, mute order, and running state.
    public var onSetMute: @MainActor @Sendable (MuteButtonRequest) -> Void
    public var onSetFloatingControlEnabled: @MainActor @Sendable (Bool) -> Void
    public var onOpenFloatingWindow: @MainActor @Sendable () -> Void
    public var onCloseFloatingWindow: @MainActor @Sendable () -> Void
    public var onOpenPairing: @MainActor @Sendable () -> Void
    public var onRemovePairedMac: @MainActor @Sendable () -> Void
    public var onOpenSettings: @MainActor @Sendable () -> Void
    public var onChangeVoiceProcessing: @MainActor @Sendable (VoiceProcessing) -> Void
    public var onToggleBluetoothMic: @MainActor @Sendable (Bool) -> Void
    public var onDismissNotice: @MainActor @Sendable () -> Void
    public var onRetryCredentialLoad: @MainActor @Sendable () -> Void
    public var onOpenDiagnostics: (@MainActor @Sendable () -> Void)?
    public var onOpenCaptureDiagnostics: (@MainActor @Sendable () -> Void)?

    public init(
        onStart: @escaping @MainActor @Sendable () -> Void = {},
        onStop: @escaping @MainActor @Sendable () -> Void = {},
        onSetMute: @escaping @MainActor @Sendable (MuteButtonRequest) -> Void = { _ in },
        onSetFloatingControlEnabled: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
        onOpenFloatingWindow: @escaping @MainActor @Sendable () -> Void = {},
        onCloseFloatingWindow: @escaping @MainActor @Sendable () -> Void = {},
        onOpenPairing: @escaping @MainActor @Sendable () -> Void = {},
        onRemovePairedMac: @escaping @MainActor @Sendable () -> Void = {},
        onOpenSettings: @escaping @MainActor @Sendable () -> Void = {},
        onChangeVoiceProcessing: @escaping @MainActor @Sendable (VoiceProcessing) -> Void = { _ in },
        onToggleBluetoothMic: @escaping @MainActor @Sendable (Bool) -> Void = { _ in },
        onDismissNotice: @escaping @MainActor @Sendable () -> Void = {},
        onRetryCredentialLoad: @escaping @MainActor @Sendable () -> Void = {},
        onOpenDiagnostics: (@MainActor @Sendable () -> Void)? = nil,
        onOpenCaptureDiagnostics: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.onStart = onStart
        self.onStop = onStop
        self.onSetMute = onSetMute
        self.onSetFloatingControlEnabled = onSetFloatingControlEnabled
        self.onOpenFloatingWindow = onOpenFloatingWindow
        self.onCloseFloatingWindow = onCloseFloatingWindow
        self.onOpenPairing = onOpenPairing
        self.onRemovePairedMac = onRemovePairedMac
        self.onOpenSettings = onOpenSettings
        self.onChangeVoiceProcessing = onChangeVoiceProcessing
        self.onToggleBluetoothMic = onToggleBluetoothMic
        self.onDismissNotice = onDismissNotice
        self.onRetryCredentialLoad = onRetryCredentialLoad
        self.onOpenDiagnostics = onOpenDiagnostics
        self.onOpenCaptureDiagnostics = onOpenCaptureDiagnostics
    }

    public static let noop = LinkedSenderActions()
}

/// User interaction callbacks for the pairing flow sheet.
public struct PairingFlowActions: Sendable {
    public var onPasteLine: @MainActor @Sendable (String) -> Void
    public var onSubmitEntry: @MainActor @Sendable (_ address: String, _ code: String) -> Void
    public var onConfirmDestination: @MainActor @Sendable (PairingEndpoint) -> Void
    public var onEditDestination: @MainActor @Sendable () -> Void
    public var onCancelPairing: @MainActor @Sendable () -> Void
    public var onRetryPairing: @MainActor @Sendable () -> Void
    public var onRetryMetadataRefresh: @MainActor @Sendable () -> Void
    public var onFinishPairing: @MainActor @Sendable () -> Void

    public init(
        onPasteLine: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        onSubmitEntry: @escaping @MainActor @Sendable (_ address: String, _ code: String) -> Void = { _, _ in },
        onConfirmDestination: @escaping @MainActor @Sendable (PairingEndpoint) -> Void = { _ in },
        onEditDestination: @escaping @MainActor @Sendable () -> Void = {},
        onCancelPairing: @escaping @MainActor @Sendable () -> Void = {},
        onRetryPairing: @escaping @MainActor @Sendable () -> Void = {},
        onRetryMetadataRefresh: @escaping @MainActor @Sendable () -> Void = {},
        onFinishPairing: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        self.onPasteLine = onPasteLine
        self.onSubmitEntry = onSubmitEntry
        self.onConfirmDestination = onConfirmDestination
        self.onEditDestination = onEditDestination
        self.onCancelPairing = onCancelPairing
        self.onRetryPairing = onRetryPairing
        self.onRetryMetadataRefresh = onRetryMetadataRefresh
        self.onFinishPairing = onFinishPairing
    }

    public static let noop = PairingFlowActions()
}
