// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import MicOutput

/// Lock-free, allocation-free stereo sine generator invoked on the audio/drain callback thread.
/// Callers MUST quiesce callbacks via `output.replacePull(nil)` before calling `channelRMSdBFS()`.
public final class StereoToneGenerator: @unchecked Sendable {
    public let leftFreqHz: Double
    public let rightFreqHz: Double
    public let amplitude: Double

    private var leftPhase: Double = 0
    private var rightPhase: Double = 0
    private var leftSumSq: Double = 0
    private var rightSumSq: Double = 0
    private var totalFrames: UInt64 = 0

    // Optional test-only callbacks for verifying race-free quiescence ordering.
    internal var onFillEnter: (@Sendable () -> Void)?
    internal var onFillExit: (@Sendable () -> Void)?
    internal var onReadStats: (@Sendable () -> Void)?

    public init(leftFreqHz: Double, rightFreqHz: Double, amplitude: Double) {
        self.leftFreqHz = leftFreqHz
        self.rightFreqHz = rightFreqHz
        self.amplitude = min(max(amplitude, 0.0), 0.99)
    }

    public func fill(_ samples: UnsafeMutablePointer<Int16>, frames: Int, format: PCMFormat) {
        onFillEnter?()
        defer { onFillExit?() }

        guard frames > 0, format.sampleRate > 0, format.channels >= 1 else { return }
        let scale = 32767.0 * amplitude
        let leftStep = (2.0 * Double.pi * leftFreqHz) / format.sampleRate
        let rightStep = (2.0 * Double.pi * rightFreqHz) / format.sampleRate
        let twoPi = 2.0 * Double.pi
        let channels = format.channels

        var lPhase = leftPhase
        var rPhase = rightPhase
        var lSq = 0.0
        var rSq = 0.0

        for i in 0..<frames {
            let lVal = sin(lPhase)
            let rVal = sin(rPhase)
            lPhase += leftStep
            if lPhase >= twoPi { lPhase -= twoPi }
            rPhase += rightStep
            if rPhase >= twoPi { rPhase -= twoPi }

            let lSample = Int16(max(-32768.0, min(32767.0, (lVal * scale).rounded())))
            let rSample = Int16(max(-32768.0, min(32767.0, (rVal * scale).rounded())))

            let base = i * channels
            samples[base] = lSample
            if channels >= 2 {
                samples[base + 1] = rSample
                for ch in 2..<channels {
                    samples[base + ch] = lSample
                }
            }

            let lNorm = Double(lSample) / 32768.0
            let rNorm = Double(rSample) / 32768.0
            lSq += lNorm * lNorm
            rSq += rNorm * rNorm
        }

        leftPhase = lPhase
        rightPhase = rPhase
        leftSumSq += lSq
        rightSumSq += rSq
        totalFrames &+= UInt64(frames)
    }

    public func channelRMSdBFS() -> (left: Double, right: Double, frames: UInt64) {
        onReadStats?()
        guard totalFrames > 0 else { return (-120.0, -120.0, 0) }
        let lRms = sqrt(leftSumSq / Double(totalFrames))
        let rRms = sqrt(rightSumSq / Double(totalFrames))
        let lDb = lRms > 1e-6 ? 20.0 * log10(lRms) : -120.0
        let rDb = rRms > 1e-6 ? 20.0 * log10(rRms) : -120.0
        return (lDb, rDb, totalFrames)
    }
}

public struct ChannelRMSStats: Equatable, Sendable {
    public let leftDBFS: Double
    public let rightDBFS: Double
    public let frames: UInt64

    public init(leftDBFS: Double, rightDBFS: Double, frames: UInt64) {
        self.leftDBFS = leftDBFS
        self.rightDBFS = rightDBFS
        self.frames = frames
    }
}

/// Enforces detaches and quiesces the pull via `replacePull(nil)` BEFORE
/// reading the generator's mutable accumulators, avoiding any data race with render/drain threads.
public enum ToneQuiescenceCollector {
    public static func detachAndMeasure(
        output: any LoopbackOutput,
        generator: StereoToneGenerator
    ) -> ChannelRMSStats {
        output.replacePull(nil)
        let stats = generator.channelRMSdBFS()
        return ChannelRMSStats(
            leftDBFS: stats.left,
            rightDBFS: stats.right,
            frames: stats.frames
        )
    }
}
