// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import Accelerate
import Darwin
import Foundation
import MicLinkCore
import os

// MARK: - DEBUG-Only Output Chirp Onset Detector
// Excluded from Release builds as a whole file in `project.yml`.

public struct DetectedChirpEvent: Equatable, Sendable {
    public let index: Int
    public let templateID: Int
    public let onsetHostNs: UInt64
    public let correlation: Double
    public let signalRMS: Double
    public let sampleRate: Double
    public let callbackFrames: Int

    public func toDictionary() -> [String: Any] {
        [
            "index": index,
            "templateID": templateID,
            "onsetHostNs": onsetHostNs,
            "correlation": correlation,
            "signalRMS": signalRMS,
            "sampleRate": sampleRate,
            "callbackFrames": callbackFrames,
        ]
    }
}

public struct ChirpDetectorSnapshot: Sendable {
    public let events: [DetectedChirpEvent]
    public let droppedChunks: UInt64
    public let processedSamples: UInt64
    public let lastSampleRate: Double
    public let lastCallbackFrames: Int
}

/// Generates unit-L2-norm zero-mean Float matched-filter templates matching `SimulatorChirpTemplates`
/// at any CoreAudio output sample rate (44.1 kHz, 48 kHz, 96 kHz, etc.).
public enum MacDebugChirpTemplates {
    public static let referenceSampleRate: Double = 48_000.0
    public static let referenceDurationSamples: Int = 1_920 // 40 ms
    public static let referenceFadeSamples: Int = 96 // 2 ms
    public static let templateFrequenciesHz: [(Double, Double)] = [
        (500.0, 3_000.0),
        (3_000.0, 500.0),
        (700.0, 3_700.0),
        (3_700.0, 700.0),
    ]

    public static func normalizedFloatTemplates(sampleRate: Double) -> [[Float]] {
        let sr = sampleRate > 0 ? sampleRate : referenceSampleRate
        let count = max(16, Int((Double(referenceDurationSamples) * sr / referenceSampleRate).rounded()))
        let fade = max(1, Int((Double(referenceFadeSamples) * sr / referenceSampleRate).rounded()))
        let totalDurationSec = Double(count) / sr

        return templateFrequenciesHz.map { (f0, f1) in
            var raw = [Float](repeating: 0, count: count)
            var sum: Double = 0
            for n in 0..<count {
                let t = Double(n) / sr
                let phase = 2.0 * Double.pi * (f0 * t + 0.5 * (f1 - f0) * t * t / totalDurationSec)
                let env: Double
                if n < fade {
                    env = 0.5 * (1.0 - cos(Double.pi * Double(n) / Double(fade)))
                } else if n >= count - fade {
                    env = 0.5 * (1.0 - cos(Double.pi * Double(count - 1 - n) / Double(fade)))
                } else {
                    env = 1.0
                }
                let val = sin(phase) * env
                raw[n] = Float(val)
                sum += val
            }
            let mean = Float(sum / Double(count))
            var normSq: Float = 0
            for i in 0..<count {
                raw[i] -= mean
                normSq += raw[i] * raw[i]
            }
            let invNorm = normSq > 1e-12 ? (1.0 / sqrt(normSq)) : 1.0
            for i in 0..<count {
                raw[i] *= invNorm
            }
            return raw
        }
    }
}

/// Real-time-safe output chirp onset detector owned for the lifetime of `DebugOutputAudioProbe`.
/// Enabled/disabled atomically without locking or replacing observers on the audio thread.
public final class DebugChirpDetector: @unchecked Sendable {
    private static let ringCapacity = 512
    private static let maxFramesPerChunk = 4_096

    private final class ChunkSlot {
        let samples: UnsafeMutablePointer<Float>
        var frameCount: Int = 0
        var sampleRate: Double = 48_000.0
        var callbackHostNs: UInt64 = 0

        init() {
            samples = UnsafeMutablePointer<Float>.allocate(capacity: DebugChirpDetector.maxFramesPerChunk)
            samples.initialize(repeating: 0, count: DebugChirpDetector.maxFramesPerChunk)
        }

        deinit {
            samples.deinitialize(count: DebugChirpDetector.maxFramesPerChunk)
            samples.deallocate()
        }
    }

    private struct ChunkAnchor {
        let startGlobalSample: Int64
        let frameCount: Int
        let callbackHostNs: UInt64
        let sampleRate: Double
    }

    private struct ResultsState {
        var events: [DetectedChirpEvent] = []
        var processedSamples: UInt64 = 0
        var lastSampleRate: Double = 48_000.0
        var lastCallbackFrames: Int = 0
    }

    private let ring: [ChunkSlot]
    private let writeIndex = AnalyzerAtomicInt64(0)
    private let readIndex = AnalyzerAtomicInt64(0)
    private let droppedChunksAtomic = AnalyzerAtomicInt64(0)
    private let activeFlag = AnalyzerAtomicInt32(0)

    private let processQueue = DispatchQueue(label: "do.claude.skymic.mac.debugchirp", qos: .utility)
    private let lifecycleLock = NSLock()
    private var pollTimer: DispatchSourceTimer?
    private let runningFlag = AnalyzerAtomicInt32(0)

    private let resultsLock = OSAllocatedUnfairLock<ResultsState>(initialState: ResultsState())

    // Consumer-exclusive state (accessed strictly on `processQueue`).
    private var currentSampleRate: Double = 48_000.0
    private var templates: [[Float]] = MacDebugChirpTemplates.normalizedFloatTemplates(sampleRate: 48_000.0)
    private var buffer: [Float] = []
    private var bufferStartGlobalSample: Int64 = 0
    private var nextGlobalSample: Int64 = 0
    private var scanGlobalSample: Int64 = 0
    private var anchors: [ChunkAnchor] = []
    private var nextEventIndex: Int = 0

    public init() {
        var slots: [ChunkSlot] = []
        slots.reserveCapacity(Self.ringCapacity)
        for _ in 0..<Self.ringCapacity {
            slots.append(ChunkSlot())
        }
        self.ring = slots
        self.buffer.reserveCapacity(96_000)
        self.anchors.reserveCapacity(256)
    }

    deinit {
        // Never synchronously enter `processQueue` in `deinit`.
        activeFlag.store(0)
        runningFlag.store(0)
        lifecycleLock.lock()
        let timer = pollTimer
        pollTimer = nil
        lifecycleLock.unlock()
        timer?.cancel()
    }

    public var isRunning: Bool {
        runningFlag.load() != 0
    }

    /// Resets prior state and atomically enables chirp capture on the preallocated SPSC ring.
    public func startMonitoring() {
        disableAndDrainOnControlThread()
        processQueue.sync {
            let w = self.writeIndex.load()
            self.readIndex.store(w)
            self.droppedChunksAtomic.store(0)
            self.buffer.removeAll(keepingCapacity: true)
            self.anchors.removeAll(keepingCapacity: true)
            self.bufferStartGlobalSample = 0
            self.nextGlobalSample = 0
            self.scanGlobalSample = 0
            self.nextEventIndex = 0
            self.resultsLock.withLock { s in
                s.events.removeAll(keepingCapacity: true)
                s.processedSamples = 0
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: processQueue)
        timer.schedule(deadline: .now() + .milliseconds(15), repeating: .milliseconds(15), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            self?.drainAndAnalyzeOnQueue()
        }
        lifecycleLock.lock()
        pollTimer = timer
        lifecycleLock.unlock()
        runningFlag.store(1)
        activeFlag.store(1)
        timer.resume()
    }

    /// Disables audio-thread ingestion, stops polling, drains ALL queued chunks on `processQueue`,
    /// and ONLY THEN captures and returns the final snapshot.
    @discardableResult
    public func stopMonitoringAndSnapshot() -> ChirpDetectorSnapshot {
        disableAndDrainOnControlThread()
        return snapshot()
    }

    /// Non-blocking shutdown disable safe to invoke from MainActor during app termination.
    public func disableAsync() {
        activeFlag.store(0)
        runningFlag.store(0)
        lifecycleLock.lock()
        let timer = pollTimer
        pollTimer = nil
        lifecycleLock.unlock()
        timer?.cancel()
    }

    private func disableAndDrainOnControlThread() {
        activeFlag.store(0)
        runningFlag.store(0)
        lifecycleLock.lock()
        let timer = pollTimer
        pollTimer = nil
        lifecycleLock.unlock()
        timer?.cancel()
        processQueue.sync {
            self.drainAndAnalyzeOnQueue()
        }
    }

    /// Real-time audio-thread entry point: strictly wait-free, lock-free, allocation-free.
    @inline(__always)
    public func ingestOnAudioThread(
        samples: UnsafePointer<Int16>,
        frames: Int,
        format: PCMFormat,
        callbackHostNs: UInt64
    ) {
        guard activeFlag.load() != 0, frames > 0, format.channels > 0 else { return }
        let w = writeIndex.load()
        let r = readIndex.load()
        guard (w - r) < Int64(Self.ringCapacity) else {
            _ = droppedChunksAtomic.addAndFetch(1)
            return
        }
        let slot = ring[Int(w % Int64(Self.ringCapacity))]
        let copyFrames = min(frames, Self.maxFramesPerChunk)
        let ch = format.channels
        let invScale: Float = 1.0 / 32768.0
        let dst = slot.samples

        if ch >= 2 {
            var i = 0
            while i < copyFrames {
                let base = i &* ch
                dst[i] = Float(Int32(samples[base]) &+ Int32(samples[base &+ 1])) * (0.5 * invScale)
                i &+= 1
            }
        } else {
            var i = 0
            while i < copyFrames {
                dst[i] = Float(samples[i]) * invScale
                i &+= 1
            }
        }
        slot.frameCount = copyFrames
        slot.sampleRate = format.sampleRate > 0 ? format.sampleRate : 48_000.0
        slot.callbackHostNs = callbackHostNs
        writeIndex.store(w &+ 1)
    }

    /// Synchronous drain helper for deterministic unit tests.
    public func flushForTesting() {
        processQueue.sync {
            self.drainAndAnalyzeOnQueue()
        }
    }

    /// Enables direct ingestion in tests without attaching an `OutputSampleAnalyzer`.
    public func enableForTesting() {
        activeFlag.store(1)
    }

    public func snapshot() -> ChirpDetectorSnapshot {
        let dropped = UInt64(max(0, droppedChunksAtomic.load()))
        return resultsLock.withLock { s in
            ChirpDetectorSnapshot(
                events: s.events,
                droppedChunks: dropped,
                processedSamples: s.processedSamples,
                lastSampleRate: s.lastSampleRate,
                lastCallbackFrames: s.lastCallbackFrames
            )
        }
    }

    // MARK: - Background Matched Filter (Runs Exclusively on `processQueue`)

    private func drainAndAnalyzeOnQueue() {
        var r = readIndex.load()
        let w = writeIndex.load()
        guard r < w else { return }

        var latestFrames = 0
        var latestRate = currentSampleRate

        while r < w {
            let slot = ring[Int(r % Int64(Self.ringCapacity))]
            let count = slot.frameCount
            let rate = slot.sampleRate
            let hostNs = slot.callbackHostNs
            if count > 0 {
                if abs(rate - currentSampleRate) > 1.0 {
                    // Sample rate changed: reset sliding buffer and rebuild templates cleanly.
                    currentSampleRate = rate
                    templates = MacDebugChirpTemplates.normalizedFloatTemplates(sampleRate: rate)
                    buffer.removeAll(keepingCapacity: true)
                    anchors.removeAll(keepingCapacity: true)
                    bufferStartGlobalSample = nextGlobalSample
                    scanGlobalSample = nextGlobalSample
                }
                anchors.append(ChunkAnchor(
                    startGlobalSample: nextGlobalSample,
                    frameCount: count,
                    callbackHostNs: hostNs,
                    sampleRate: rate
                ))
                let slice = UnsafeBufferPointer(start: slot.samples, count: count)
                buffer.append(contentsOf: slice)
                nextGlobalSample += Int64(count)
                latestFrames = count
                latestRate = rate
            }
            r &+= 1
            readIndex.store(r)
        }

        if latestFrames > 0 {
            let capturedRate = latestRate
            let capturedFrames = latestFrames
            let capturedProcessed = UInt64(max(0, nextGlobalSample))
            resultsLock.withLock { s in
                s.processedSamples = capturedProcessed
                s.lastSampleRate = capturedRate
                s.lastCallbackFrames = capturedFrames
            }
        }

        detectChirpsInBufferOnQueue()
    }

    private func detectChirpsInBufferOnQueue() {
        guard let firstTemplate = templates.first else { return }
        let templateLen = firstTemplate.count
        let refineRadius = max(64, Int((0.025 * currentSampleRate).rounded())) // ±25 ms peak refinement
        let refractorySamples = max(templateLen * 2, Int((0.35 * currentSampleRate).rounded())) // 350 ms refractory
        let coarseStride = 4
        let triggerThreshold: Float = 0.45
        let confirmThreshold: Float = 0.55
        let minWindowRMS: Float = 0.008

        let totalBuffered = buffer.count
        guard totalBuffered >= templateLen + refineRadius else { return }

        var localPos = Int(max(0, scanGlobalSample - bufferStartGlobalSample))
        let maxCoarseStart = totalBuffered - templateLen - refineRadius

        buffer.withUnsafeBufferPointer { bufPtr in
            guard let base = bufPtr.baseAddress else { return }

            while localPos <= maxCoarseStart {
                let winPtr = base.advanced(by: localPos)
                var sumSq: Float = 0
                vDSP_svesq(winPtr, 1, &sumSq, vDSP_Length(templateLen))
                let rms = sqrt(sumSq / Float(templateLen))
                if rms < minWindowRMS {
                    localPos += coarseStride
                    continue
                }

                let norm = sqrt(sumSq)
                var coarseBest: Float = 0
                for tmpl in templates {
                    var dot: Float = 0
                    tmpl.withUnsafeBufferPointer { tPtr in
                        vDSP_dotpr(winPtr, 1, tPtr.baseAddress!, 1, &dot, vDSP_Length(templateLen))
                    }
                    let ncc = abs(dot) / max(norm, 1e-9)
                    if ncc > coarseBest {
                        coarseBest = ncc
                    }
                }

                if coarseBest >= triggerThreshold {
                    let refineStart = max(0, localPos - refineRadius)
                    let refineEnd = min(totalBuffered - templateLen, localPos + refineRadius)
                    var bestScore: Float = 0
                    var bestTemplateID: Int = 0
                    var bestOffset: Int = localPos
                    var bestRMS: Float = rms

                    for pos in refineStart...refineEnd {
                        let p = base.advanced(by: pos)
                        var sSq: Float = 0
                        vDSP_svesq(p, 1, &sSq, vDSP_Length(templateLen))
                        let rVal = sqrt(sSq / Float(templateLen))
                        guard rVal >= minWindowRMS else { continue }
                        let nVal = sqrt(sSq)
                        for tid in 0..<templates.count {
                            var dot: Float = 0
                            templates[tid].withUnsafeBufferPointer { tPtr in
                                vDSP_dotpr(p, 1, tPtr.baseAddress!, 1, &dot, vDSP_Length(templateLen))
                            }
                            let score = abs(dot) / max(nVal, 1e-9)
                            if score > bestScore {
                                bestScore = score
                                bestTemplateID = tid
                                bestOffset = pos
                                bestRMS = rVal
                            }
                        }
                    }

                    if bestScore >= confirmThreshold {
                        let peakGlobalSample = bufferStartGlobalSample + Int64(bestOffset)
                        if let (onsetHostNs, sr, cbFrames) = hostTimestamp(forGlobalSample: peakGlobalSample) {
                            let ev = DetectedChirpEvent(
                                index: nextEventIndex,
                                templateID: bestTemplateID,
                                onsetHostNs: onsetHostNs,
                                correlation: Double(bestScore),
                                signalRMS: Double(bestRMS),
                                sampleRate: sr,
                                callbackFrames: cbFrames
                            )
                            nextEventIndex += 1
                            resultsLock.withLock { s in
                                if s.events.count >= 512 {
                                    s.events.removeFirst(s.events.count - 511)
                                }
                                s.events.append(ev)
                            }
                        }
                        localPos = bestOffset + refractorySamples
                        continue
                    }
                }

                localPos += coarseStride
            }
        }

        scanGlobalSample = bufferStartGlobalSample + Int64(localPos)

        // Trim consumed prefix while retaining `refineRadius` lookback samples.
        let keepFromLocal = min(buffer.count, max(0, localPos - refineRadius))
        if keepFromLocal > 8_192 {
            buffer.removeFirst(keepFromLocal)
            bufferStartGlobalSample += Int64(keepFromLocal)
            while anchors.count > 1,
                  anchors[0].startGlobalSample + Int64(anchors[0].frameCount) <= bufferStartGlobalSample
            {
                anchors.removeFirst()
            }
        }
    }

    private func hostTimestamp(forGlobalSample sampleIndex: Int64) -> (UInt64, Double, Int)? {
        guard !anchors.isEmpty else { return nil }
        // Binary search for the anchor containing `sampleIndex`.
        var lo = 0
        var hi = anchors.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let a = anchors[mid]
            let end = a.startGlobalSample + Int64(a.frameCount)
            if sampleIndex < a.startGlobalSample {
                hi = mid - 1
            } else if sampleIndex >= end {
                lo = mid + 1
            } else {
                let offset = sampleIndex - a.startGlobalSample
                let offsetNs = UInt64(llround(Double(offset) * 1_000_000_000.0 / a.sampleRate))
                return (a.callbackHostNs &+ offsetNs, a.sampleRate, a.frameCount)
            }
        }
        // Fallback to nearest anchor.
        let nearest = anchors[min(max(lo, 0), anchors.count - 1)]
        let deltaSamples = sampleIndex - nearest.startGlobalSample
        let deltaNs = llround(Double(deltaSamples) * 1_000_000_000.0 / nearest.sampleRate)
        let hostNs = deltaNs >= 0 ? (nearest.callbackHostNs &+ UInt64(deltaNs)) : (nearest.callbackHostNs &- UInt64(-deltaNs))
        return (hostNs, nearest.sampleRate, nearest.frameCount)
    }
}
#endif
