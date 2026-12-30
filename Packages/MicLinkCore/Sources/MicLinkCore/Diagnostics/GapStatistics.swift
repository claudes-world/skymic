// SPDX-License-Identifier: MIT

import Foundation

/// Pure statistics accumulator for inter-callback timing gaps, callback frame-size spread
/// (bucketed by frame size and sample rate), rendered audio duration, and exact-zero unmuted silence detection.
/// Stores numbers and timing metrics only; never stores audio samples.
public struct GapStatistics: Equatable, Codable, Sendable {
    public static let defaultGapThresholdSeconds: Double = 1.0
    public static let defaultDiscontinuityThresholdSeconds: Double = 0.25
    public static let maxTrackedBuckets: Int = 16

    public let gapThresholdSeconds: Double
    public private(set) var callbackCount: UInt64 = 0
    public private(set) var longestGapSeconds: Double = 0
    public private(set) var gapsOverThreshold: UInt64 = 0
    public private(set) var lastGapSeconds: Double?
    public private(set) var firstCallbackTime: Double?
    public private(set) var lastCallbackTime: Double?
    public private(set) var renderedAudioSeconds: Double = 0

    public private(set) var callbackSizeSpread = CallbackSizeSpread()
    public private(set) var silentInput = SilentInputStatistics()

    private var currentZeroRunFlagged = false
    private var currentZeroRunFrames: UInt64 = 0
    private var currentZeroRunRate: Double = 0
    private var currentRateTotalZeroFrames: UInt64 = 0
    private var currentRateTotalRenderedFrames: UInt64 = 0
    private var currentAccumulationRate: Double = 0
    private var completedExactZeroSeconds: Double = 0
    private var completedRenderedAudioSeconds: Double = 0
    private var finalizedGapAt: Double?

    public init(gapThresholdSeconds: Double = GapStatistics.defaultGapThresholdSeconds) {
        self.gapThresholdSeconds = gapThresholdSeconds
    }

    /// Records a single audio callback arriving at `timestampSeconds` (monotonic clock in seconds).
    public mutating func recordCallback(at timestampSeconds: Double) {
        guard timestampSeconds.isFinite, timestampSeconds >= 0 else { return }
        finalizedGapAt = nil

        if firstCallbackTime == nil {
            firstCallbackTime = timestampSeconds
        }

        if let previous = lastCallbackTime {
            let gap = timestampSeconds - previous
            if gap >= 0 {
                lastGapSeconds = gap
                if gap > longestGapSeconds {
                    longestGapSeconds = gap
                }
                if gap > gapThresholdSeconds {
                    gapsOverThreshold += 1
                }
                lastCallbackTime = timestampSeconds
            }
        } else {
            lastCallbackTime = timestampSeconds
        }

        callbackCount += 1
    }

    /// Records a callback with its frame size, sample rate, and exact-zero/mute flags.
    public mutating func recordCallback(
        at timestampSeconds: Double,
        frames: UInt32,
        sampleRate: Double,
        allZero: Bool,
        muted: Bool
    ) {
        guard timestampSeconds.isFinite, timestampSeconds >= 0 else { return }

        let previousTime = lastCallbackTime
        recordCallback(at: timestampSeconds)

        if frames > 0 {
            let effectiveRate = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : 48_000.0
            let rateHz = UInt32(effectiveRate.rounded())

            // Break the current zero run on discontinuity or sample rate change.
            if let prev = previousTime {
                let gap = timestampSeconds - prev
                let expectedDuration = Double(frames) / effectiveRate
                let discontinuityCutoff = max(Self.defaultDiscontinuityThresholdSeconds, expectedDuration * 4.0)
                if gap > discontinuityCutoff {
                    breakZeroRun()
                }
            }

            if currentAccumulationRate > 0 && abs(effectiveRate - currentAccumulationRate) > 0.5 {
                completedRenderedAudioSeconds += Double(currentRateTotalRenderedFrames) / currentAccumulationRate
                completedExactZeroSeconds += Double(currentRateTotalZeroFrames) / currentAccumulationRate
                currentRateTotalRenderedFrames = 0
                currentRateTotalZeroFrames = 0
                breakZeroRun()
            }
            currentAccumulationRate = effectiveRate

            if callbackSizeSpread.callbackCount == 0 || frames < callbackSizeSpread.minFrames {
                callbackSizeSpread.minFrames = frames
            }
            if frames > callbackSizeSpread.maxFrames {
                callbackSizeSpread.maxFrames = frames
            }
            callbackSizeSpread.lastFrames = frames
            callbackSizeSpread.totalFrames += UInt64(frames)
            callbackSizeSpread.callbackCount += 1

            if let idx = callbackSizeSpread.buckets.firstIndex(where: { $0.frames == frames && $0.sampleRateHz == rateHz }) {
                let existing = callbackSizeSpread.buckets[idx]
                callbackSizeSpread.buckets[idx] = CallbackSizeBucket(
                    frames: frames,
                    sampleRateHz: rateHz,
                    count: existing.count + 1
                )
            } else if callbackSizeSpread.buckets.count < Self.maxTrackedBuckets {
                callbackSizeSpread.buckets.append(CallbackSizeBucket(frames: frames, sampleRateHz: rateHz, count: 1))
            } else {
                callbackSizeSpread.overflowCount += 1
            }

            currentRateTotalRenderedFrames += UInt64(frames)
            renderedAudioSeconds = completedRenderedAudioSeconds + Double(currentRateTotalRenderedFrames) / effectiveRate

            if !muted && allZero {
                if currentZeroRunRate > 0 && abs(effectiveRate - currentZeroRunRate) > 0.5 {
                    breakZeroRun()
                }
                currentZeroRunRate = effectiveRate
                currentZeroRunFrames += UInt64(frames)
                currentRateTotalZeroFrames += UInt64(frames)

                let runSeconds = Double(currentZeroRunFrames) / effectiveRate
                silentInput.exactZeroCallbacks += 1
                silentInput.totalExactZeroSeconds = completedExactZeroSeconds + Double(currentRateTotalZeroFrames) / effectiveRate
                silentInput.currentExactZeroRunSeconds = runSeconds
                if runSeconds > silentInput.longestExactZeroRunSeconds {
                    silentInput.longestExactZeroRunSeconds = runSeconds
                }
                // Exact comparison on accumulated frames at consistent rate avoids per-buffer rounding drift.
                let thresholdFrames = effectiveRate * SilentInputStatistics.defaultFaultThresholdSeconds
                if !currentZeroRunFlagged && Double(currentZeroRunFrames) > thresholdFrames {
                    currentZeroRunFlagged = true
                    silentInput.runsOverOneSecond += 1
                }
            } else {
                breakZeroRun()
            }
        }
    }

    /// Breaks an active exact-zero run (e.g. on interruption, unit restart, or render error)
    /// while preserving cumulative exact-zero totals, historical maxima, and gap history.
    public mutating func breakZeroRun() {
        currentZeroRunFrames = 0
        currentZeroRunRate = 0
        currentZeroRunFlagged = false
        silentInput.currentExactZeroRunSeconds = 0
    }

    /// Returns the elapsed time since the most recent callback at `now`, or `nil` if no callback has arrived.
    public func ongoingGap(at now: Double) -> Double? {
        guard let last = lastCallbackTime, now.isFinite else { return nil }
        return max(0, now - last)
    }

    /// Returns startup latency from `sessionStart` to the first callback, or `nil` if none arrived yet.
    public func startupLatency(sessionStart: Double) -> Double? {
        guard let first = firstCallbackTime, sessionStart.isFinite else { return nil }
        return max(0, first - sessionStart)
    }

    /// Effective longest gap including any currently outstanding gap at `now`, without mutating or double-counting.
    public func effectiveLongestGap(at now: Double) -> Double {
        guard finalizedGapAt == nil, let outstanding = ongoingGap(at: now) else {
            return longestGapSeconds
        }
        return max(longestGapSeconds, outstanding)
    }

    /// Effective count of gaps over threshold including any currently outstanding gap at `now`, without double-counting.
    public func effectiveGapsOverThreshold(at now: Double) -> UInt64 {
        guard finalizedGapAt == nil, let outstanding = ongoingGap(at: now) else {
            return gapsOverThreshold
        }
        return gapsOverThreshold + (outstanding > gapThresholdSeconds ? 1 : 0)
    }

    /// Finalizes any outstanding gap at `now` (e.g. on Stop or terminal failure) without double-counting.
    public mutating func finalize(at now: Double) {
        guard finalizedGapAt == nil, now.isFinite else { return }
        if let outstanding = ongoingGap(at: now) {
            if outstanding > longestGapSeconds {
                longestGapSeconds = outstanding
            }
            if outstanding > gapThresholdSeconds {
                gapsOverThreshold += 1
            }
            lastGapSeconds = outstanding
        }
        breakZeroRun()
        finalizedGapAt = now
    }

    /// Projects pre-aggregated real-time counters into this struct without running Swift on the audio thread.
    public mutating func applySnapshot(
        callbackCount: UInt64,
        longestGapSeconds: Double,
        gapsOverThreshold: UInt64,
        lastGapSeconds: Double?,
        firstCallbackTime: Double? = nil,
        lastCallbackTime: Double? = nil,
        renderedAudioSeconds: Double? = nil,
        callbackSizeSpread: CallbackSizeSpread? = nil,
        silentInput: SilentInputStatistics? = nil
    ) {
        self.callbackCount = callbackCount
        self.longestGapSeconds = longestGapSeconds.isFinite ? max(0, longestGapSeconds) : 0
        self.gapsOverThreshold = gapsOverThreshold
        if let lastGap = lastGapSeconds, lastGap.isFinite, lastGap >= 0 {
            self.lastGapSeconds = lastGap
        } else {
            self.lastGapSeconds = nil
        }
        if let firstCallbackTime, firstCallbackTime.isFinite {
            self.firstCallbackTime = firstCallbackTime
        }
        if let lastCallbackTime, lastCallbackTime.isFinite {
            self.lastCallbackTime = lastCallbackTime
        }
        if let renderedAudioSeconds, renderedAudioSeconds.isFinite {
            self.renderedAudioSeconds = max(0, renderedAudioSeconds)
        }
        if let callbackSizeSpread {
            self.callbackSizeSpread = callbackSizeSpread
        }
        if let silentInput {
            self.silentInput = silentInput
            self.currentZeroRunFlagged = silentInput.isFaultActive
        }
        self.finalizedGapAt = nil
    }

    public mutating func reset() {
        callbackCount = 0
        longestGapSeconds = 0
        gapsOverThreshold = 0
        lastGapSeconds = nil
        firstCallbackTime = nil
        lastCallbackTime = nil
        renderedAudioSeconds = 0
        callbackSizeSpread = CallbackSizeSpread()
        silentInput = SilentInputStatistics()
        currentZeroRunFlagged = false
        currentZeroRunFrames = 0
        currentZeroRunRate = 0
        currentRateTotalZeroFrames = 0
        currentRateTotalRenderedFrames = 0
        currentAccumulationRate = 0
        completedExactZeroSeconds = 0
        completedRenderedAudioSeconds = 0
        finalizedGapAt = nil
    }
}
