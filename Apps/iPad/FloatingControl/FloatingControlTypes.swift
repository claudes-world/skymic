// SPDX-License-Identifier: MIT
import Foundation

/// Confirmed capture lifecycle seen by the floating control.
/// Deliberately independent of any concrete capture or networking types.
public enum FloatingCaptureState: Equatable, Hashable, Sendable {
    case on
    case paused
    case off
}

/// The single input value pushed into `FloatingControlController`.
/// Always represents confirmed capture state, never a merely requested mute state.
public struct FloatingControlInput: Equatable, Sendable {
    public var captureState: FloatingCaptureState
    public var muted: Bool
    /// Normalized input level in `0.0 ... 1.0`. Non-finite values clamp to `0.0`.
    public var inputLevel: Double

    public init(captureState: FloatingCaptureState, muted: Bool, inputLevel: Double) {
        self.captureState = captureState
        self.muted = muted
        if inputLevel.isFinite {
            self.inputLevel = min(max(inputLevel, 0.0), 1.0)
        } else {
            self.inputLevel = 0.0
        }
    }

    public static let off = FloatingControlInput(captureState: .off, muted: false, inputLevel: 0.0)
}

/// Visual state rendered into the floating Picture-in-Picture window.
public enum FloatingDisplayState: Equatable, Hashable, Sendable {
    case micOn
    case muted
    case paused
    case off

    public var label: String {
        switch self {
        case .micOn:
            return "MIC ON"
        case .muted:
            return "MUTED"
        case .paused:
            return "PAUSED"
        case .off:
            return "OFF"
        }
    }
}

/// Exact visible content of one rendered floating-control frame.
/// Two equal specs produce visually identical frames, so redraws happen only on change.
public struct FloatingFrameSpec: Equatable, Hashable, Sendable {
    public static let maxLevelSegments = 12
    public static let activeLevelFloor = 0.02
    /// Short real-level history (~4.8 s at 5 Hz) rendered as a quiet background wave on `MIC ON`.
    public static let waveformSampleCount = 24

    public let displayState: FloatingDisplayState
    /// Number of lit level segments (`0 ... maxLevelSegments`). Always `0` outside `.micOn`.
    public let levelSegments: Int
    /// Quantized real input level history (`0 ... maxLevelSegments`), oldest to newest.
    /// Always empty outside `.micOn`, and all zeros when silent.
    public let waveformHistory: [UInt8]
    /// When `true` in `.muted`, renders the `TAP AGAIN TO UNMUTE` line beneath `MUTED`.
    /// Always `false` outside `.muted`.
    public let showTapAgainToUnmute: Bool

    public var subtitle: String? {
        (displayState == .muted && showTapAgainToUnmute) ? "TAP AGAIN TO UNMUTE" : nil
    }

    public var isWaveformFlat: Bool {
        waveformHistory.allSatisfy { $0 == 0 }
    }

    public init(
        displayState: FloatingDisplayState,
        levelSegments: Int,
        waveformHistory: [UInt8] = [],
        showTapAgainToUnmute: Bool = false
    ) {
        self.displayState = displayState
        if displayState == .micOn {
            let clampedLevel = min(max(levelSegments, 0), Self.maxLevelSegments)
            self.levelSegments = clampedLevel
            self.waveformHistory = Self.normalizeWaveformHistory(waveformHistory, latestLevel: clampedLevel)
            self.showTapAgainToUnmute = false
        } else {
            self.levelSegments = 0
            self.waveformHistory = []
            self.showTapAgainToUnmute = (displayState == .muted) && showTapAgainToUnmute
        }
    }

    public init(
        input: FloatingControlInput,
        waveformHistory: [UInt8] = [],
        showTapAgainToUnmute: Bool = false
    ) {
        let state = Self.displayState(for: input)
        let segments: Int
        if state == .micOn {
            segments = Self.quantizedLevelSegments(for: input.inputLevel)
        } else {
            segments = 0
        }
        self.init(
            displayState: state,
            levelSegments: segments,
            waveformHistory: waveformHistory,
            showTapAgainToUnmute: showTapAgainToUnmute
        )
    }

    public static func displayState(for input: FloatingControlInput) -> FloatingDisplayState {
        switch input.captureState {
        case .off:
            return .off
        case .paused:
            return .paused
        case .on:
            return input.muted ? .muted : .micOn
        }
    }

    public static func quantizedLevelSegments(for normalizedLevel: Double) -> Int {
        guard normalizedLevel.isFinite, normalizedLevel > activeLevelFloor else {
            return 0
        }
        let clamped = min(max(normalizedLevel, 0.0), 1.0)
        return min(maxLevelSegments, max(1, Int(ceil(clamped * Double(maxLevelSegments)))))
    }

    public static func normalizeWaveformHistory(_ history: [UInt8], latestLevel: Int) -> [UInt8] {
        let maxByte = UInt8(maxLevelSegments)
        let count = waveformSampleCount
        if history.isEmpty {
            if latestLevel <= 0 {
                return Array(repeating: 0, count: count)
            }
            var result = Array(repeating: UInt8(0), count: count)
            result[count - 1] = min(UInt8(latestLevel), maxByte)
            return result
        }
        let clamped = history.map { min($0, maxByte) }
        if clamped.count >= count {
            return Array(clamped.suffix(count))
        }
        return Array(repeating: UInt8(0), count: count - clamped.count) + clamped
    }
}

/// Event that requires a two-tap Play confirmation or guards Play after opening the window.
public enum FloatingUnmuteGuardReason: String, Equatable, Hashable, Sendable {
    case audioInterruption = "audioInterruption"
    case mediaServicesReset = "mediaServicesReset"
    case pipSuspension = "pipSuspension"
    case windowOpened = "windowOpened"
}

/// Exact eligibility of the Play control in the floating window at the current moment.
/// Mirrors `FloatingControlStateMachine.handlePiPSetPlaying(true, nowNs:)` one-to-one so UI copy
/// never promises an action that will be refused.
public enum FloatingPlayEligibility: Equatable, Hashable, Sendable {
    case unmuteInOneTap
    case tapAgainToUnmute
    case needsTwoTapsToUnmute
    case refusedPostOpenGuard
    case refusedInterrupted
    case refusedCapturePaused
    case refusedCaptureOff
    case refusedWindowSuspended
    case refusedWindowClosed
    case alreadyUnmuted
}

/// One diagnostic record of a floating Picture-in-Picture callback and the app's action.
/// Contains only event kinds, monotonic timestamps, and action labels — never audio or private data.
public struct FloatingCallbackRecord: Equatable, Codable, Sendable {
    public let monotonicNs: UInt64
    public let kind: String
    public let action: String

    public init(monotonicNs: UInt64, kind: String, action: String) {
        self.monotonicNs = monotonicNs
        self.kind = kind
        self.action = action
    }
}

/// Structured mute request emitted by `FloatingControlStateMachine` / `FloatingControlController`
/// so the serialized runner owner knows the exact origin and two-tap confirmation.
public enum FloatingMuteAction: Equatable, Sendable {
    /// PiP Pause (`setPlaying(false)`): always mutes immediately.
    case pause
    /// PiP Play (`setPlaying(true)`): deliberate unmute.
    case play(twoTapConfirmed: Bool)

    public var requestedMuted: Bool {
        switch self {
        case .pause:
            return true
        case .play:
            return false
        }
    }
}

/// Host-facing status of the floating Picture-in-Picture window.
public enum FloatingWindowStatus: Equatable, Sendable {
    case disabled
    case unsupported
    case ready
    case starting
    case open
    case suspended
    case failed(String)

    /// True when the system PiP session exists (either visible `.open` or `.suspended`).
    public var isOpen: Bool {
        switch self {
        case .open, .suspended:
            return true
        case .disabled, .unsupported, .ready, .starting, .failed:
            return false
        }
    }

    /// True strictly when the floating window is actively visible on screen (`.open` only).
    public var isActivelyVisible: Bool {
        self == .open
    }
}
