// SPDX-License-Identifier: GPL-3.0-only

import CoreGraphics
import Foundation
import MicLinkCore

// MARK: - SkyMic Floating Island Pure Model & Geometry

/// Compact visual mode for the SkyMic Mac floating island.
public enum IslandVisualState: Equatable, Sendable {
    /// No active session (idle or asleep): island stays hidden.
    case hidden
    /// Live unmuted audio flowing to BlackHole (red dot + real sound waves).
    case live(impaired: Bool)
    /// Connected and confirmed muted on iPad (crossed microphone + "Muted", no waves).
    case muted
    /// Mute state cannot be confirmed (control timeout, unanswered mute request, or >250 ms audio while muted;
    /// remote mute /). Shows "Mute unknown" alongside real arriving sound waves.
    case muteUnknown
    /// Connected while iPad microphone capture is paused for a known reason (pause sign + "Paused").
    case paused(SenderPauseReason)
    /// Connecting or reconnecting after stall (reconnect sign + "Connecting" or "Reconnecting").
    case reconnecting(isInitialConnect: Bool)
    /// Session active, but BlackHole 2ch output is missing or failed (warning sign + "No Output").
    case outputProblem
}

/// Pure immutable view model projected from `MacReceiverModel` for the SkyMic floating island.
public struct IslandModel: Equatable, Sendable {
    public let visualState: IslandVisualState
    public let deviceName: String
    /// Plain-language status title directly from `MacReceiverModel` / `ReceiverStateCatalog`.
    public let statusTitle: String
    public let statusBadge: String
    public let statusSubtitle: String?
    public let statusTone: StatusTone
    public let muteControl: RemoteMuteControlState
    public let isReplacementInProgress: Bool

    public init(
        visualState: IslandVisualState,
        deviceName: String,
        statusTitle: String,
        statusBadge: String,
        statusSubtitle: String?,
        statusTone: StatusTone,
        muteControl: RemoteMuteControlState,
        isReplacementInProgress: Bool = false
    ) {
        self.visualState = visualState
        self.deviceName = deviceName
        self.statusTitle = statusTitle
        self.statusBadge = statusBadge
        self.statusSubtitle = statusSubtitle
        self.statusTone = statusTone
        self.muteControl = muteControl
        self.isReplacementInProgress = isReplacementInProgress
    }

    public var isVisible: Bool {
        visualState != .hidden
    }

    /// True when real audio samples arriving at BlackHole should drive the waveform bars
    /// (live unmuted playout AND `Mute unknown`, so the user can see for himself if sound arrives).
    public var showsLiveWaves: Bool {
        switch visualState {
        case .live, .muteUnknown:
            return true
        case .hidden, .muted, .paused, .reconnecting, .outputProblem:
            return false
        }
    }

    /// Compact label shown next to the state sign in non-live small states.
    public var compactWord: String? {
        switch visualState {
        case .hidden, .live:
            return nil
        case .muted:
            return "Muted"
        case .muteUnknown:
            return "Mute unknown"
        case .paused:
            return "Paused"
        case .reconnecting(let isInitialConnect):
            return isInitialConnect ? "Connecting" : "Reconnecting"
        case .outputProblem:
            return "No Output"
        }
    }

    /// Compact SF Symbol name for non-live small states and large header badge.
    public var stateSymbolName: String? {
        switch visualState {
        case .hidden, .live:
            return nil
        case .muted:
            return "mic.slash.fill"
        case .muteUnknown:
            return "questionmark.circle.fill"
        case .paused:
            return "pause.circle.fill"
        case .reconnecting:
            return "arrow.triangle.2.circlepath"
        case .outputProblem:
            return "exclamationmark.triangle.fill"
        }
    }

    /// Accessibility summary describing the SkyMic island state.
    public var accessibilitySummary: String {
        switch visualState {
        case .hidden:
            return "SkyMic inactive"
        case .live(let impaired):
            return impaired
                ? "SkyMic live from \(deviceName), connection impaired"
                : "SkyMic live from \(deviceName)"
        case .muted:
            return "SkyMic muted on \(deviceName)"
        case .muteUnknown:
            return "SkyMic: Mute unknown on \(deviceName)"
        case .paused:
            return "SkyMic paused on \(deviceName): \(statusTitle)"
        case .reconnecting(let isInitialConnect):
            return isInitialConnect
                ? "SkyMic connecting to \(deviceName)"
                : "SkyMic reconnecting to \(deviceName)"
        case .outputProblem:
            return "SkyMic output problem: \(statusTitle)"
        }
    }

    /// Projects `MacReceiverModel` into `IslandModel` without adding independent state rules.
    public static func from(_ model: MacReceiverModel) -> IslandModel {
        let visualState: IslandVisualState
        if model.asleep {
            visualState = .hidden
        } else {
            switch model.connection {
            case .idle:
                visualState = .hidden
            case .answering, .verifying:
                visualState = .reconnecting(isInitialConnect: model.replacement == .none)
            case .receiving(senderMuted: false):
                if model.isOutputProblem {
                    visualState = .outputProblem
                } else if model.muteStateUnknown {
                    visualState = .muteUnknown
                } else {
                    visualState = .live(impaired: model.controlDelayed)
                }
            case .receiving(senderMuted: true):
                if model.isOutputProblem {
                    visualState = .outputProblem
                } else if model.muteStateUnknown {
                    visualState = .muteUnknown
                } else {
                    visualState = .muted
                }
            case .paused(let reason):
                if model.isOutputProblem {
                    visualState = .outputProblem
                } else {
                    visualState = model.muteStateUnknown ? .muteUnknown : .paused(reason)
                }
            case .stalled:
                visualState = .reconnecting(isInitialConnect: false)
            }
        }

        return IslandModel(
            visualState: visualState,
            deviceName: model.pairedDevice?.name ?? "Device",
            statusTitle: model.connectionStateTitle,
            statusBadge: model.statusBadgeText,
            statusSubtitle: model.connectionStateSubtitle,
            statusTone: model.statusTone,
            muteControl: model.muteControl,
            isReplacementInProgress: model.replacement != .none
        )
    }
}

// MARK: - Lock-Free Real-Audio Waveform Engine (Zero Synthetic Animation)

/// Converts real lock-free BlackHole output dBFS readings into a symmetric 7-bar voice envelope
/// (centre 5 bars shown in small mode, all 7 in large mode).
///
/// Guarantees:
/// - Silence (`<= silenceFloorDBFS`) collapses strictly to all zeros (`0.0`) with zero synthetic wobble.
/// - Every bar height derives strictly from real BlackHole samples delayed by at most 3 ticks (~100 ms at 30 Hz).
/// - `didChange` is `false` whenever quantized bar heights have not changed, eliminating needless redraws.
public struct IslandWaveEngine: Equatable, Sendable {
    public static let barCount: Int = 7
    public static let smallBarRange: Range<Int> = 1..<6
    public static let historyLength: Int = 4
    public static let silenceFloorDBFS: Float = -56.0
    public static let ceilingDBFS: Float = -6.0
    public static let maxRefreshHz: Double = 30.0
    public static let activeTickIntervalNs: UInt64 = 33_333_333 // 30 Hz
    public static let silentIdleTickIntervalNs: UInt64 = 100_000_000 // 10 Hz atomic poll while flat
    public static let changeThreshold: Double = 0.015

    /// Symmetric contour weights across `[0, 1, 2, 3, 4, 5, 6]`.
    private static let contourWeights: [Double] = [0.48, 0.70, 0.88, 1.00, 0.88, 0.70, 0.48]

    /// Delay-line tap index into `history` (`0` = newest sample at centre, `3` = 3 ticks old at edges).
    private static let delayTapIndices: [Int] = [3, 2, 1, 0, 1, 2, 3]

    private var smoothedEnergy: Double = 0.0
    private var history: [Double] = Array(repeating: 0.0, count: IslandWaveEngine.historyLength)
    public private(set) var bars: [Double] = Array(repeating: 0.0, count: IslandWaveEngine.barCount)
    public private(set) var consecutiveSilentTicks: Int = 0

    public init() {}

    /// Maps an RMS dBFS reading from BlackHole to `[0.0, 1.0]` with a hard silence gate.
    public static func normalizedEnergy(fromDBFS dbfs: Float) -> Double {
        guard dbfs.isFinite, dbfs > silenceFloorDBFS else {
            return 0.0
        }
        let span = Double(ceilingDBFS - silenceFloorDBFS)
        let clamped = min(max(Double(dbfs - silenceFloorDBFS) / span, 0.0), 1.0)
        // Mild perceptual curve so normal conversational speech (-32..-14 dBFS) reads clearly.
        return pow(clamped, 0.85)
    }

    public struct StepResult: Equatable, Sendable {
        public let bars: [Double]
        public let didChange: Bool
        public let isSilent: Bool
    }

    /// Resets immediately to flat silence (used on mute, pause, hide, or non-live state).
    @discardableResult
    public mutating func reset() -> StepResult {
        smoothedEnergy = 0.0
        history = Array(repeating: 0.0, count: Self.historyLength)
        consecutiveSilentTicks = 0
        let zeros = Array(repeating: 0.0, count: Self.barCount)
        let changed = bars != zeros
        bars = zeros
        return StepResult(bars: zeros, didChange: changed, isSilent: true)
    }

    /// Ingests one real BlackHole level sample (at <= 30 Hz while visible).
    public mutating func ingest(dbfs: Float, active: Bool) -> StepResult {
        guard active else {
            return reset()
        }

        let target = Self.normalizedEnergy(fromDBFS: dbfs)
        if target > smoothedEnergy {
            // Fast attack for responsive voice onset.
            smoothedEnergy = smoothedEnergy + (target - smoothedEnergy) * 0.70
        } else {
            // Clean decay strictly toward the lower real sample; snap to 0 below 0.012.
            smoothedEnergy = smoothedEnergy + (target - smoothedEnergy) * 0.42
            if smoothedEnergy < 0.012 && target == 0.0 {
                smoothedEnergy = 0.0
            }
        }

        // Shift real sample history outward from centre.
        for idx in stride(from: Self.historyLength - 1, through: 1, by: -1) {
            history[idx] = history[idx - 1]
        }
        history[0] = smoothedEnergy

        var candidate = Array(repeating: 0.0, count: Self.barCount)
        var allZero = true
        for i in 0..<Self.barCount {
            let sample = history[Self.delayTapIndices[i]]
            let weighted = sample * Self.contourWeights[i]
            let quantized = weighted < 0.01 ? 0.0 : (weighted * 100.0).rounded() / 100.0
            candidate[i] = min(max(quantized, 0.0), 1.0)
            if candidate[i] > 0.0 {
                allZero = false
            }
        }

        if allZero && target == 0.0 {
            consecutiveSilentTicks += 1
        } else {
            consecutiveSilentTicks = 0
        }

        var didChange = false
        for i in 0..<Self.barCount {
            if abs(candidate[i] - bars[i]) >= Self.changeThreshold || (candidate[i] == 0.0 && bars[i] != 0.0) {
                didChange = true
                break
            }
        }

        if didChange {
            bars = candidate
        }

        return StepResult(bars: bars, didChange: didChange, isSilent: allZero && target == 0.0)
    }

    /// Returns static representative waveform bars strictly for deterministic catalog preview renders.
    public static func previewBars(forDBFS dbfs: Float?) -> [Double] {
        guard let dbfs else {
            return Array(repeating: 0.0, count: barCount)
        }
        let e = normalizedEnergy(fromDBFS: dbfs)
        guard e > 0 else {
            return Array(repeating: 0.0, count: barCount)
        }
        // Subtle natural voice envelope snapshot around the measured level for static preview stills.
        let envelope: [Double] = [0.46, 0.72, 0.90, 1.00, 0.86, 0.66, 0.42]
        return envelope.map { min(1.0, max(0.0, ($0 * e * 100.0).rounded() / 100.0)) }
    }
}

// MARK: - Top-Edge Screen Positioning & Jump Desktop Resolution Adaptation

/// Pure geometry calculator keeping the SkyMic island cleanly below the menu bar on the
/// menu-bar display across Jump Desktop resolution changes, notched displays, and dragging.
public enum IslandGeometryCalculator: Sendable {
    public static let topMargin: CGFloat = 6.0
    public static let horizontalEdgeMargin: CGFloat = 8.0
    public static let defaultHorizontalRatio: Double = 0.5
    public static let smallHeight: CGFloat = 32.0
    public static let largeWidth: CGFloat = 324.0
    public static let smallCornerRadius: CGFloat = 16.0
    public static let largeCornerRadius: CGFloat = 24.0

    /// Returns the panel frame anchored below the menu bar (or below any hardware notch in
    /// full-screen mode) at `horizontalRatio` in `0...1`, clamped strictly inside `visibleFrame`.
    public static func panelFrame(
        panelSize: CGSize,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        safeAreaTop: CGFloat = 0.0,
        horizontalRatio: Double = defaultHorizontalRatio
    ) -> CGRect {
        let clampedRatio = min(max(horizontalRatio.isFinite ? horizontalRatio : defaultHorizontalRatio, 0.0), 1.0)
        let menuBarBottomY = min(visibleFrame.maxY, screenFrame.maxY - max(0.0, safeAreaTop))
        let topEdgeY = menuBarBottomY - topMargin
        let originY = max(visibleFrame.minY + horizontalEdgeMargin, topEdgeY - panelSize.height)

        let minX = visibleFrame.minX + horizontalEdgeMargin
        let maxX = max(minX, visibleFrame.maxX - horizontalEdgeMargin - panelSize.width)
        let originX = (minX + (maxX - minX) * CGFloat(clampedRatio)).rounded()

        return CGRect(
            x: originX,
            y: originY.rounded(),
            width: panelSize.width.rounded(),
            height: panelSize.height.rounded()
        )
    }

    /// Clamps a dragged horizontal origin X strictly inside `visibleFrame`'s top edge.
    public static func clampedOriginX(
        _ proposedX: CGFloat,
        panelWidth: CGFloat,
        visibleFrame: CGRect
    ) -> CGFloat {
        let minX = visibleFrame.minX + horizontalEdgeMargin
        let maxX = max(minX, visibleFrame.maxX - horizontalEdgeMargin - panelWidth)
        return min(max(proposedX, minX), maxX).rounded()
    }

    /// Converts an origin X along `visibleFrame` back into a resolution-independent `0...1` ratio
    /// so the island preserves its relative horizontal placement when Jump Desktop resizes the display.
    public static func horizontalRatio(
        forOriginX originX: CGFloat,
        panelWidth: CGFloat,
        visibleFrame: CGRect
    ) -> Double {
        let minX = visibleFrame.minX + horizontalEdgeMargin
        let maxX = max(minX, visibleFrame.maxX - horizontalEdgeMargin - panelWidth)
        let span = maxX - minX
        guard span > 0.5 else { return defaultHorizontalRatio }
        let raw = Double((originX - minX) / span)
        return min(max(raw, 0.0), 1.0)
    }
}
