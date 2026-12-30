// SPDX-License-Identifier: MIT
import ActivityKit
import Foundation

/// Shared Live Activity contract compiled into both the host app (`iPadMic`) and the
/// widget extension (`iPadMicWidgets`, bundle id `do.claude.skymic.widgets`).
///
/// Never stores audio samples, keys, addresses, paired Mac names, or secrets — only lightweight
/// confirmed UI state, quantized input level bars, the capture session start time, the muted
/// state's authoritative mute order, and floating-window button visibility (well under
/// ActivityKit's 4 KB ContentState limit).
public struct MicLinkActivityAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        /// Distinct visual state for compact/minimal/expanded/Lock Screen indicators (shape + color,
        /// never color alone).
        ///
        /// Priority order:
        /// 1. `.unavailable` — ended or expired neutral state (no historical mic state or controls)
        /// 2. `.muted` — always visible as muted, including while recovering, connecting, or paused
        /// 3. `.paused` — capture is in a known pause (not muted), no waves
        /// 4. `.waiting` — connecting, verifying, recovering, checking route, or waiting for Mac
        ///    (amber color like paused, distinct symbol, no waves)
        /// 5. `.live` — red dot and Live ONLY while sound is really sent to the Mac
        public enum MicVisualState: String, Codable, Hashable, Sendable {
            case live
            case muted
            case paused
            case waiting
            case unavailable
        }

        /// Semantic visual emphasis matching `iPadSenderModel.IndicatorTone`.
        public enum StatusTone: String, Codable, Hashable, Sendable {
            case live
            case active
            case caution
            case warning
            case critical
            case neutral
        }

        public static let barCount: Int = 6
        public static let maxBarLevel: UInt8 = 10
        public static let silenceThresholdDBFS: Double = -54.0
        public static let peakDBFS: Double = -6.0
        public static let flatBars: [UInt8] = Array(repeating: 0, count: barCount)

        public var micState: MicVisualState
        /// Confirmed mute state owned by `SenderMachine` and confirmed by capture.
        public var isMuted: Bool
        /// Authoritative runner mute order of the muted state this Unmute button was drawn from
        /// . Zero whenever `isMuted == false` (a mute never needs a number).
        public var muteOrder: UInt64
        /// True when capture is in a confirmed known pause (disables Unmute until capture resumes).
        public var isCapturePaused: Bool
        /// True only when the Floating Window option is on AND the device supports Picture-in-Picture;
        /// otherwise the Mute/Unmute button uses the full width.
        public var showFloatingWindowButton: Bool
        /// Short single-word badge beside the leading icon in expanded Dynamic Island.
        public var shortBadgeText: String
        /// Plain-language primary status headline (one fact, no separators, no Mac name).
        public var statusTitle: String
        /// Plain-language connection or pause line (one fact, no separators, no Mac name).
        public var connectionStatus: String
        public var statusTone: StatusTone
        /// Quantized recent input level bars (`0...maxBarLevel`), length `barCount`.
        /// Always flat (`allSatisfy { $0 == 0 }`) unless `micState == .live && !useElapsedTimer`.
        public var levelBars: [UInt8]
        /// True once the activity's 120-update waveform budget is spent; replaces waves with
        /// `Text(sessionStartedAt, style: .timer)` so nothing looks frozen and zero updates are needed.
        public var useElapsedTimer: Bool
        /// Start date of the active capture session for `Text(sessionStartedAt, style: .timer)`.
        public var sessionStartedAt: Date

        public init(
            micState: MicVisualState,
            isMuted: Bool,
            muteOrder: UInt64 = 0,
            isCapturePaused: Bool = false,
            showFloatingWindowButton: Bool = false,
            shortBadgeText: String,
            statusTitle: String,
            connectionStatus: String,
            statusTone: StatusTone,
            levelBars: [UInt8],
            useElapsedTimer: Bool = false,
            sessionStartedAt: Date = Date(timeIntervalSince1970: 0)
        ) {
            self.micState = micState
            self.isMuted = isMuted
            self.muteOrder = isMuted ? muteOrder : 0
            self.isCapturePaused = isCapturePaused
            self.showFloatingWindowButton = (micState == .unavailable) ? false : showFloatingWindowButton
            self.shortBadgeText = shortBadgeText
            self.statusTitle = statusTitle
            self.connectionStatus = connectionStatus
            self.statusTone = statusTone
            let timerActive = (micState == .live) && useElapsedTimer
            self.useElapsedTimer = timerActive
            self.sessionStartedAt = sessionStartedAt
            if micState == .live && !timerActive {
                self.levelBars = Self.normalizedBars(levelBars)
            } else {
                self.levelBars = Self.flatBars
            }
        }

        public var isUnmuteDisabled: Bool {
            isMuted && isCapturePaused
        }

        public var isWaveformFlat: Bool {
            levelBars.allSatisfy { $0 == 0 }
        }

        /// Neutral final content supplied whenever ending a Live Activity deliberately so a retained
        /// Lock Screen banner never displays historical microphone state or actionable controls.
        public static func unavailableFinal(sessionStartedAt: Date = Date(timeIntervalSince1970: 0)) -> ContentState {
            ContentState(
                micState: .unavailable,
                isMuted: false,
                muteOrder: 0,
                isCapturePaused: false,
                showFloatingWindowButton: false,
                shortBadgeText: "Ended",
                statusTitle: "Session Ended",
                connectionStatus: "Open SkyMic to check your microphone",
                statusTone: .neutral,
                levelBars: flatBars,
                useElapsedTimer: false,
                sessionStartedAt: sessionStartedAt
            )
        }

        /// Quantizes an input RMS level in dBFS into `0...maxBarLevel`.
        /// Non-finite or values at/below `silenceThresholdDBFS` map to `0`.
        public static func quantizeLevel(dBFS: Double?) -> UInt8 {
            guard let dBFS, dBFS.isFinite, dBFS > silenceThresholdDBFS else {
                return 0
            }
            let clamped = min(max(dBFS, silenceThresholdDBFS), peakDBFS)
            let normalized = (clamped - silenceThresholdDBFS) / (peakDBFS - silenceThresholdDBFS)
            let scaled = Int(ceil(normalized * Double(maxBarLevel)))
            return UInt8(min(Int(maxBarLevel), max(1, scaled)))
        }

        /// Normalizes any bar array to exact length `barCount` and valid `0...maxBarLevel` bounds.
        public static func normalizedBars(_ raw: [UInt8]) -> [UInt8] {
            let clamped = raw.suffix(barCount).map { min($0, maxBarLevel) }
            if clamped.count == barCount {
                return clamped
            }
            return Array(repeating: 0, count: barCount - clamped.count) + clamped
        }

        /// Shifts the short level history left by one slot and appends the newest quantized bar.
        public static func appendingLevel(_ level: UInt8, to bars: [UInt8]) -> [UInt8] {
            var next = normalizedBars(bars)
            next.removeFirst()
            next.append(min(level, maxBarLevel))
            return next
        }

        /// Encoded JSON byte size for invariant verification against ActivityKit's 4 KB cap.
        public var encodedJSONByteCount: Int {
            (try? JSONEncoder().encode(self).count) ?? Int.max
        }
    }

    /// Capture-epoch-scoped identifier.
    /// Stays the same across activity replacements within the same capture epoch so delayed
    /// Mute / Floating Window intents are never dropped during replacement, and rotates on every
    /// new capture epoch (invalidated immediately on stop).
    public let sessionID: UUID

    public init(sessionID: UUID) {
        self.sessionID = sessionID
    }
}
