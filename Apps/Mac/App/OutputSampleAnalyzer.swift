// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import MicLinkCore
import os

// MARK: - Production Output Sample Level & Continuity Meter (Zero Input Side, Zero FFT)

public struct OutputAudioAnalysis: Equatable, Sendable {
    public let deviceCallbacks: UInt64
    public let nonSilentCallbacks: UInt64
    public let sampleRateHz: Double
    public let levelDBFS: Float
    public let leftLevelDBFS: Float
    public let rightLevelDBFS: Float
    public let longestCallbackGapMs: Double
    public let longestNonSilentGapMs: Double
    public let gapsOver100Ms: UInt64
    public let firstNonSilentMonotonicMs: UInt64?
    public let lastNonSilentMonotonicMs: UInt64?
    public let isReceivingNonSilentAudio: Bool
    public let lastCallbackFrames: Int

    public static let empty = OutputAudioAnalysis(
        deviceCallbacks: 0,
        nonSilentCallbacks: 0,
        sampleRateHz: 48_000,
        levelDBFS: -120.0,
        leftLevelDBFS: -120.0,
        rightLevelDBFS: -120.0,
        longestCallbackGapMs: 0,
        longestNonSilentGapMs: 0,
        gapsOver100Ms: 0,
        firstNonSilentMonotonicMs: nil,
        lastNonSilentMonotonicMs: nil,
        isReceivingNonSilentAudio: false,
        lastCallbackFrames: 0
    )
}

#if DEBUG
/// Lifetime-bound, lock-free real-time observer interface for DEBUG probes (pitch FFT,
/// chirp onset detector, per-route-generation host-clock timestamps). Installed once at
/// `OutputSampleAnalyzer.init` and never replaced or locked on the audio thread.
public protocol OutputSampleDebugObserver: AnyObject, Sendable {
    func onDeviceChanged(_ active: Bool, sampleRate: Double?)
    func onContinuityWindowReset(epoch: Int64)
    func onRoutePullReplaced(generation: UInt64)
    func ingestOnAudioThread(
        samples: UnsafePointer<Int16>,
        frames: Int,
        format: PCMFormat,
        routeGeneration: UInt64,
        peak: Int32,
        epoch: Int64
    )
}
#endif

/// Lock-free, allocation-free output level and callback-continuity meter observing the exact
/// Int16 stereo samples pulled by the BlackHole 2ch AUHAL output unit (`onDevice == true`).
/// Never opens an input side and never requires microphone permission.
public final class OutputSampleAnalyzer: @unchecked Sendable {
    public static let nonSilentPeakThreshold: Int32 = 32 // ~ -60 dBFS
    private static let gapThresholdNs: UInt64 = 100_000_000 // 100 ms

    private let clock: any MonotonicClock
    private let onDeviceFlag = AnalyzerAtomicInt32(0)

    // Real-time atomic metrics (single writer on AUHAL render thread, read off-thread).
    private let sampleRateAtomic = AnalyzerAtomicInt64(48_000)
    private let deviceCallbacksAtomic = AnalyzerAtomicInt64(0)
    private let nonSilentCallbacksAtomic = AnalyzerAtomicInt64(0)
    private let lastCallbackNsAtomic = AnalyzerAtomicInt64(0)
    private let longestCallbackGapNsAtomic = AnalyzerAtomicInt64(0)
    private let firstNonSilentMsAtomic = AnalyzerAtomicInt64(-1)
    private let lastNonSilentMsAtomic = AnalyzerAtomicInt64(-1)
    private let nonSilentRunStartMsAtomic = AnalyzerAtomicInt64(-1)
    private let lastNonSilentNsAtomic = AnalyzerAtomicInt64(0)
    private let longestNonSilentGapNsAtomic = AnalyzerAtomicInt64(0)
    private let gapsOver100MsAtomic = AnalyzerAtomicInt64(0)
    private let lastCallbackFramesAtomic = AnalyzerAtomicInt64(0)
    private let levelDBFSBits = AnalyzerAtomicInt32(Int32(bitPattern: Float(-120.0).bitPattern))
    private let leftLevelDBFSBits = AnalyzerAtomicInt32(Int32(bitPattern: Float(-120.0).bitPattern))
    private let rightLevelDBFSBits = AnalyzerAtomicInt32(Int32(bitPattern: Float(-120.0).bitPattern))
    private let windowEpoch = AnalyzerAtomicInt64(1)
    private let lastObservedEpoch = AnalyzerAtomicInt64(0)

    #if DEBUG
    /// Immutable lifetime reference: never locked, never mutated, never released on the audio thread.
    public let debugObserver: (any OutputSampleDebugObserver)?

    public init(
        clock: any MonotonicClock = ContinuousMonotonicClock(),
        debugObserver: (any OutputSampleDebugObserver)? = nil
    ) {
        self.clock = clock
        self.debugObserver = debugObserver
    }
    #else
    public init(clock: any MonotonicClock = ContinuousMonotonicClock()) {
        self.clock = clock
    }
    #endif

    /// Lock-free current output level in dBFS (safe from any thread).
    public var fastLevelDBFS: Float {
        Float(bitPattern: UInt32(bitPattern: levelDBFSBits.load()))
    }

    /// Lock-free monotonic timestamp (`ms`) when the current uninterrupted run of non-silent
    /// output (`> -56 dBFS`) started, or `nil` when silent.
    public var nonSilentAudioRunStartMs: UInt64? {
        let raw = nonSilentRunStartMsAtomic.load()
        guard raw >= 0 else { return nil }
        return UInt64(bitPattern: raw)
    }

    /// Off-audio-thread reset to silence when the playout pull is detached.
    public func resetLevelToSilence() {
        let silenceBits = Int32(bitPattern: Float(-120.0).bitPattern)
        levelDBFSBits.store(silenceBits)
        leftLevelDBFSBits.store(silenceBits)
        rightLevelDBFSBits.store(silenceBits)
        nonSilentRunStartMsAtomic.store(-1)
    }

    public func setOnDevice(_ active: Bool, sampleRate: Double? = nil) {
        if let sampleRate, sampleRate > 0 {
            sampleRateAtomic.store(Int64(sampleRate.rounded()))
        }
        onDeviceFlag.store(active ? 1 : 0)
        if !active {
            lastCallbackNsAtomic.store(0)
            nonSilentRunStartMsAtomic.store(-1)
            levelDBFSBits.store(Int32(bitPattern: Float(-120.0).bitPattern))
            leftLevelDBFSBits.store(Int32(bitPattern: Float(-120.0).bitPattern))
            rightLevelDBFSBits.store(Int32(bitPattern: Float(-120.0).bitPattern))
        }
        #if DEBUG
        debugObserver?.onDeviceChanged(active, sampleRate: sampleRate)
        #endif
    }

    /// Resets continuity/gap counters and first-non-silent markers.
    public func resetContinuityWindow() {
        let nextEpoch = windowEpoch.addAndFetch(1)
        deviceCallbacksAtomic.store(0)
        nonSilentCallbacksAtomic.store(0)
        lastCallbackNsAtomic.store(0)
        longestCallbackGapNsAtomic.store(0)
        firstNonSilentMsAtomic.store(-1)
        lastNonSilentMsAtomic.store(-1)
        nonSilentRunStartMsAtomic.store(-1)
        lastNonSilentNsAtomic.store(0)
        longestNonSilentGapNsAtomic.store(0)
        gapsOver100MsAtomic.store(0)
        #if DEBUG
        debugObserver?.onContinuityWindowReset(epoch: nextEpoch)
        #else
        _ = nextEpoch
        #endif
    }

    #if DEBUG
    internal func notifyRoutePullReplaced(generation: UInt64) {
        debugObserver?.onRoutePullReplaced(generation: generation)
    }
    #endif

    /// Real-time audio-thread entry point: strictly wait-free, lock-free, allocation-free.
    @inline(__always)
    public func recordOnAudioThread(
        samples: UnsafePointer<Int16>,
        frames: Int,
        format: PCMFormat,
        routeGeneration: UInt64 = 0
    ) {
        guard onDeviceFlag.load() != 0, frames > 0, format.channels > 0 else { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let curEpoch = windowEpoch.load()
        if lastObservedEpoch.load() != curEpoch {
            lastObservedEpoch.store(curEpoch)
            lastCallbackNsAtomic.store(0)
            lastNonSilentNsAtomic.store(0)
        }

        if format.sampleRate > 0 {
            sampleRateAtomic.store(Int64(format.sampleRate.rounded()))
        }

        let prevCbNs = UInt64(bitPattern: lastCallbackNsAtomic.load())
        if prevCbNs != 0 && nowNs > prevCbNs {
            let gap = nowNs - prevCbNs
            let prevLongest = UInt64(bitPattern: longestCallbackGapNsAtomic.load())
            if gap > prevLongest {
                longestCallbackGapNsAtomic.store(Int64(bitPattern: gap))
            }
        }
        lastCallbackNsAtomic.store(Int64(bitPattern: nowNs))
        lastCallbackFramesAtomic.store(Int64(frames))
        _ = deviceCallbacksAtomic.addAndFetch(1)

        let ch = format.channels
        var sumSqL: Double = 0
        var sumSqR: Double = 0
        var peak: Int32 = 0

        if ch >= 2 {
            var i = 0
            while i < frames {
                let base = i &* ch
                let l = Int32(samples[base])
                let r = Int32(samples[base &+ 1])
                let absL = l < 0 ? -l : l
                let absR = r < 0 ? -r : r
                if absL > peak { peak = absL }
                if absR > peak { peak = absR }
                let fl = Double(l)
                let fr = Double(r)
                sumSqL += fl * fl
                sumSqR += fr * fr
                i &+= 1
            }
        } else {
            var i = 0
            while i < frames {
                let s = Int32(samples[i])
                let absS = s < 0 ? -s : s
                if absS > peak { peak = absS }
                let fs = Double(s)
                sumSqL += fs * fs
                sumSqR += fs * fs
                i &+= 1
            }
        }

        #if DEBUG
        debugObserver?.ingestOnAudioThread(
            samples: samples,
            frames: frames,
            format: format,
            routeGeneration: routeGeneration,
            peak: peak,
            epoch: curEpoch
        )
        #else
        _ = routeGeneration
        #endif

        let invN = 1.0 / Double(frames)
        let rmsL = sqrt(sumSqL * invN) / 32768.0
        let rmsR = sqrt(sumSqR * invN) / 32768.0
        let rmsStereo = sqrt(0.5 * (sumSqL + sumSqR) * invN) / 32768.0

        let dbfsL: Float = rmsL > 1e-6 ? Float(20.0 * log10(rmsL)) : -120.0
        let dbfsR: Float = rmsR > 1e-6 ? Float(20.0 * log10(rmsR)) : -120.0
        let dbfsStereo: Float = rmsStereo > 1e-6 ? Float(20.0 * log10(rmsStereo)) : -120.0

        leftLevelDBFSBits.store(Int32(bitPattern: dbfsL.bitPattern))
        rightLevelDBFSBits.store(Int32(bitPattern: dbfsR.bitPattern))
        levelDBFSBits.store(Int32(bitPattern: dbfsStereo.bitPattern))

        if dbfsStereo > -56.0 {
            let nowMs = Int64(bitPattern: clock.nowMs())
            if nonSilentRunStartMsAtomic.load() < 0 {
                nonSilentRunStartMsAtomic.store(nowMs)
            }
        } else {
            let prevNonSilentNs = UInt64(bitPattern: lastNonSilentNsAtomic.load())
            if prevNonSilentNs == 0 || (nowNs > prevNonSilentNs && (nowNs - prevNonSilentNs) > 80_000_000) {
                nonSilentRunStartMsAtomic.store(-1)
            }
        }

        if peak >= Self.nonSilentPeakThreshold {
            let nowMs = Int64(bitPattern: clock.nowMs())
            _ = nonSilentCallbacksAtomic.addAndFetch(1)
            if firstNonSilentMsAtomic.load() < 0 {
                firstNonSilentMsAtomic.store(nowMs)
            }
            lastNonSilentMsAtomic.store(nowMs)

            let prevNonSilentNs = UInt64(bitPattern: lastNonSilentNsAtomic.load())
            if prevNonSilentNs != 0 && nowNs > prevNonSilentNs {
                let gap = nowNs - prevNonSilentNs
                let prevLongest = UInt64(bitPattern: longestNonSilentGapNsAtomic.load())
                if gap > prevLongest {
                    longestNonSilentGapNsAtomic.store(Int64(bitPattern: gap))
                }
                if gap > Self.gapThresholdNs {
                    _ = gapsOver100MsAtomic.addAndFetch(1)
                }
            }
            lastNonSilentNsAtomic.store(Int64(bitPattern: nowNs))
        }
    }

    /// Lock-free snapshot of output level and callback continuity metrics.
    public func snapshot() -> OutputAudioAnalysis {
        let sr = Double(max(8_000, sampleRateAtomic.load()))
        let cbCount = UInt64(max(0, deviceCallbacksAtomic.load()))
        let nonSilentCount = UInt64(max(0, nonSilentCallbacksAtomic.load()))
        let level = Float(bitPattern: UInt32(bitPattern: levelDBFSBits.load()))
        let levelL = Float(bitPattern: UInt32(bitPattern: leftLevelDBFSBits.load()))
        let levelR = Float(bitPattern: UInt32(bitPattern: rightLevelDBFSBits.load()))
        let firstRaw = firstNonSilentMsAtomic.load()
        let lastRaw = lastNonSilentMsAtomic.load()
        let lastFrames = Int(max(0, lastCallbackFramesAtomic.load()))
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let lastNonSilentNs = UInt64(bitPattern: lastNonSilentNsAtomic.load())

        let recordedLongestNonSilentNs = UInt64(bitPattern: longestNonSilentGapNsAtomic.load())
        let activeNow = onDeviceFlag.load() != 0
        var effectiveLongestNonSilentNs = recordedLongestNonSilentNs
        var effectiveGapsOver100 = UInt64(max(0, gapsOver100MsAtomic.load()))

        if activeNow && lastNonSilentNs != 0 && nowNs > lastNonSilentNs {
            let ongoingGap = nowNs - lastNonSilentNs
            if ongoingGap > effectiveLongestNonSilentNs {
                effectiveLongestNonSilentNs = ongoingGap
            }
            if ongoingGap > Self.gapThresholdNs {
                effectiveGapsOver100 += 1
            }
        }

        let recentNonSilent = activeNow && lastNonSilentNs != 0 && nowNs >= lastNonSilentNs && (nowNs - lastNonSilentNs) < 250_000_000

        return OutputAudioAnalysis(
            deviceCallbacks: cbCount,
            nonSilentCallbacks: nonSilentCount,
            sampleRateHz: sr,
            levelDBFS: level,
            leftLevelDBFS: levelL,
            rightLevelDBFS: levelR,
            longestCallbackGapMs: Double(UInt64(bitPattern: longestCallbackGapNsAtomic.load())) / 1_000_000.0,
            longestNonSilentGapMs: Double(effectiveLongestNonSilentNs) / 1_000_000.0,
            gapsOver100Ms: effectiveGapsOver100,
            firstNonSilentMonotonicMs: firstRaw >= 0 ? UInt64(bitPattern: firstRaw) : nil,
            lastNonSilentMonotonicMs: lastRaw >= 0 ? UInt64(bitPattern: lastRaw) : nil,
            isReceivingNonSilentAudio: recentNonSilent,
            lastCallbackFrames: lastFrames
        )
    }
}

final class AnalyzerAtomicInt32: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Int32>
    init(_ initial: Int32) {
        storage = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        storage.initialize(to: initial)
    }
    deinit { storage.deallocate() }
    @inline(__always) func load() -> Int32 { OSAtomicAdd32Barrier(0, storage) }
    @inline(__always) func store(_ value: Int32) {
        while true {
            let cur = load()
            if OSAtomicCompareAndSwap32Barrier(cur, value, storage) { return }
        }
    }
    @inline(__always) func exchange(_ newValue: Int32) -> Int32 {
        while true {
            let cur = load()
            if OSAtomicCompareAndSwap32Barrier(cur, newValue, storage) { return cur }
        }
    }
}

final class AnalyzerAtomicInt64: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Int64>
    init(_ initial: Int64) {
        storage = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        storage.initialize(to: initial)
    }
    deinit { storage.deallocate() }
    @inline(__always) func load() -> Int64 { OSAtomicAdd64Barrier(0, storage) }
    @inline(__always) func store(_ value: Int64) {
        while true {
            let cur = load()
            if OSAtomicCompareAndSwap64Barrier(cur, value, storage) { return }
        }
    }
    @inline(__always) func compareExchange(expected: Int64, desired: Int64) -> Bool {
        OSAtomicCompareAndSwap64Barrier(expected, desired, storage)
    }
    @inline(__always) func addAndFetch(_ delta: Int64) -> Int64 {
        OSAtomicAdd64Barrier(delta, storage)
    }
}

/// Reference-boxed stream event handler eliminating `OSAllocatedUnfairLock<Closure?>` inout
/// reabstraction thunks across repeated stream transitions.
private final class StreamEventHandlerBox: @unchecked Sendable {
    let handler: @Sendable (StreamEvent) -> Void
    init(_ handler: @escaping @Sendable (StreamEvent) -> Void) {
        self.handler = handler
    }
}

/// Transparent `LoopbackOutput` proxy wrapping `BlackHoleOutput` so `OutputSampleAnalyzer`
/// observes every sample buffer the BlackHole AUHAL output unit pulls without adding any input side.
public final class AnalyzedLoopbackOutput: LoopbackOutput, @unchecked Sendable {
    public let inner: any LoopbackOutput
    public let analyzer: OutputSampleAnalyzer
    private let streamEventLock = NSLock()
    private var streamEventBox: StreamEventHandlerBox?

    #if DEBUG
    private let nextRouteGenerationAtomic = AnalyzerAtomicInt64(0)
    private let activeRouteGenerationAtomic = AnalyzerAtomicInt64(0)

    /// Most recently activated non-nil route generation (0 when detached/unrouted).
    public var currentRouteGeneration: UInt64 {
        UInt64(bitPattern: activeRouteGenerationAtomic.load())
    }

    @discardableResult
    public func advanceRouteGeneration() -> UInt64 {
        let gen = UInt64(bitPattern: nextRouteGenerationAtomic.addAndFetch(1))
        activeRouteGenerationAtomic.store(Int64(bitPattern: gen))
        analyzer.notifyRoutePullReplaced(generation: gen)
        return gen
    }

    public func clearRouteGeneration() {
        activeRouteGenerationAtomic.store(0)
        analyzer.notifyRoutePullReplaced(generation: 0)
    }
    #endif

    public init(inner: any LoopbackOutput, analyzer: OutputSampleAnalyzer) {
        self.inner = inner
        self.analyzer = analyzer
        inner.onStreamEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .willStart(let timing, let onDevice):
                self.analyzer.setOnDevice(onDevice, sampleRate: timing.format.sampleRate)
            case .willStop:
                self.analyzer.setOnDevice(false)
            }
            self.streamEventLock.lock()
            let box = self.streamEventBox
            self.streamEventLock.unlock()
            box?.handler(event)
        }
    }

    public var levelDBFS: Float { inner.levelDBFS }

    public var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
        get {
            streamEventLock.lock()
            let h = streamEventBox?.handler
            streamEventLock.unlock()
            return h
        }
        set {
            let nextBox = newValue.map(StreamEventHandlerBox.init)
            streamEventLock.lock()
            streamEventBox = nextBox
            streamEventLock.unlock()
        }
    }

    public var onState: (@Sendable (UInt64, OutputState) -> Void)? {
        get { inner.onState }
        set { inner.onState = newValue }
    }

    public func replacePull(_ pull: PlayoutPull?) {
        guard let pull else {
            // Detach pull FIRST (`BlackHoleOutput.replacePull(nil)` guarantees reader
            // quiescence on return), then reset generation and silence atomics so no in-flight
            // callback can overwrite the reset.
            inner.replacePull(nil)
            #if DEBUG
            clearRouteGeneration()
            #endif
            analyzer.resetLevelToSilence()
            return
        }
        let analyzer = self.analyzer
        #if DEBUG
        let activeGen = self.activeRouteGenerationAtomic
        let wrapped: PlayoutPull = { samples, frames, format in
            pull(samples, frames, format)
            let gen = UInt64(bitPattern: activeGen.load())
            analyzer.recordOnAudioThread(samples: samples, frames: frames, format: format, routeGeneration: gen)
        }
        #else
        let wrapped: PlayoutPull = { samples, frames, format in
            pull(samples, frames, format)
            analyzer.recordOnAudioThread(samples: samples, frames: frames, format: format)
        }
        #endif
        inner.replacePull(wrapped)
    }

    public func setRunning(_ running: Bool, token: UInt64) {
        inner.setRunning(running, token: token)
    }
}
