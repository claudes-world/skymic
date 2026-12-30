// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import Accelerate
import Darwin
import Foundation
import MicLinkCore
import os

// MARK: - DEBUG-Only Lifetime Output Probe (SPSC FFT Pitch, Route-Generation Sound Timestamps, Preallocated Chirp Detector)
// Excluded from Release builds as a whole file in `project.yml`.

/// Preallocated, lifetime-bound real-time debug observer installed once on `OutputSampleAnalyzer`
/// Preallocated, lifetime-bound observer invariants:
/// - Zero locks, zero allocations, zero retain/release, zero deinit on the audio thread.
/// - 3-slot lock-free SPSC triple-buffer for race-free dominant-pitch FFT off the audio thread.
/// - 16-slot lock-free per-route-generation host-clock first/last non-silent sound markers.
/// - Owns one preallocated `DebugChirpDetector` enabled/disabled atomically and drained BEFORE snapshotting.
public final class DebugOutputAudioProbe: OutputSampleDebugObserver, @unchecked Sendable {
    private static let fftSize = 4_096
    private static let slotCount = 3
    private static let routeSlotCount = 16 // power of 2
    private static let routeSlotMask: UInt64 = 15

    private final class RouteSoundSlot {
        let generation = AnalyzerAtomicInt64(0)
        let firstHostNs = AnalyzerAtomicInt64(0)
        let lastHostNs = AnalyzerAtomicInt64(0)
    }

    // Preallocated 3-slot SPSC triple-buffer for race-free FFT pitch handoff.
    private let slotBuffers: [UnsafeMutablePointer<Float>]
    private let slotSampleRates: UnsafeMutablePointer<Double>
    private let slotEpochs: UnsafeMutablePointer<Int64>
    /// Encodes `(slotIndex << 1) | freshBit`. Initially holds slot 1 (not fresh).
    private let mailbox = AnalyzerAtomicInt32(1 << 1)

    // Producer-exclusive fields (single AUHAL render thread).
    private var producerSlot: Int = 0
    private var producerFilled: Int = 0
    private var producerLastEpoch: Int64 = 0

    private let droppedAnalysisBuffersAtomic = AnalyzerAtomicInt64(0)
    private let windowFirstNonSilentHostNsAtomic = AnalyzerAtomicInt64(0)
    private let windowLastNonSilentHostNsAtomic = AnalyzerAtomicInt64(0)
    private let windowEpochAtomic = AnalyzerAtomicInt64(1)
    private let activeOnDeviceAtomic = AnalyzerAtomicInt32(0)
    private let lastSampleRateAtomic = AnalyzerAtomicInt64(48_000)

    private let routeSlots: [RouteSoundSlot]

    // Reader-exclusive FFT state (strictly under `fftLock`, NEVER on the audio thread).
    private let fftLock = NSLock()
    private var readerSlot: Int = 2
    private var cachedPitchHz: Double?
    private var cachedPitchEpoch: Int64 = 0
    private let fftSetup: FFTSetup?
    private let hannWindow: [Float]

    /// Preallocated chirp detector kept alive for the lifetime of this probe (zero audio-thread lock/deinit).
    public let chirpDetector = DebugChirpDetector()

    public init() {
        var bufs: [UnsafeMutablePointer<Float>] = []
        bufs.reserveCapacity(Self.slotCount)
        for _ in 0..<Self.slotCount {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: Self.fftSize)
            p.initialize(repeating: 0, count: Self.fftSize)
            bufs.append(p)
        }
        self.slotBuffers = bufs
        self.slotSampleRates = UnsafeMutablePointer<Double>.allocate(capacity: Self.slotCount)
        self.slotSampleRates.initialize(repeating: 48_000.0, count: Self.slotCount)
        self.slotEpochs = UnsafeMutablePointer<Int64>.allocate(capacity: Self.slotCount)
        self.slotEpochs.initialize(repeating: 0, count: Self.slotCount)

        var rSlots: [RouteSoundSlot] = []
        rSlots.reserveCapacity(Self.routeSlotCount)
        for _ in 0..<Self.routeSlotCount {
            rSlots.append(RouteSoundSlot())
        }
        self.routeSlots = rSlots

        self.fftSetup = vDSP_create_fftsetup(vDSP_Length(12), FFTRadix(kFFTRadix2))
        var win = [Float](repeating: 0, count: Self.fftSize)
        vDSP_hann_window(&win, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_NORM))
        self.hannWindow = win
    }

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
        for p in slotBuffers {
            p.deinitialize(count: Self.fftSize)
            p.deallocate()
        }
        slotSampleRates.deinitialize(count: Self.slotCount)
        slotSampleRates.deallocate()
        slotEpochs.deinitialize(count: Self.slotCount)
        slotEpochs.deallocate()
    }

    public var droppedAnalysisBuffers: UInt64 {
        UInt64(max(0, droppedAnalysisBuffersAtomic.load()))
    }

    public var windowFirstNonSilentHostNs: UInt64? {
        let raw = UInt64(bitPattern: windowFirstNonSilentHostNsAtomic.load())
        return raw > 0 ? raw : nil
    }

    public var windowLastNonSilentHostNs: UInt64? {
        let raw = UInt64(bitPattern: windowLastNonSilentHostNsAtomic.load())
        return raw > 0 ? raw : nil
    }

    public func firstNonSilentHostNs(forRouteGeneration generation: UInt64) -> UInt64? {
        guard generation > 0 else { return nil }
        let slot = routeSlots[Int(generation & Self.routeSlotMask)]
        guard UInt64(bitPattern: slot.generation.load()) == generation else { return nil }
        let raw = UInt64(bitPattern: slot.firstHostNs.load())
        return raw > 0 ? raw : nil
    }

    public func lastNonSilentHostNs(forRouteGeneration generation: UInt64) -> UInt64? {
        guard generation > 0 else { return nil }
        let slot = routeSlots[Int(generation & Self.routeSlotMask)]
        guard UInt64(bitPattern: slot.generation.load()) == generation else { return nil }
        let raw = UInt64(bitPattern: slot.lastHostNs.load())
        return raw > 0 ? raw : nil
    }

    // MARK: - OutputSampleDebugObserver

    public func onDeviceChanged(_ active: Bool, sampleRate: Double?) {
        if let sampleRate, sampleRate > 0 {
            lastSampleRateAtomic.store(Int64(sampleRate.rounded()))
        }
        activeOnDeviceAtomic.store(active ? 1 : 0)
    }

    public func onContinuityWindowReset(epoch: Int64) {
        windowEpochAtomic.store(epoch)
        windowFirstNonSilentHostNsAtomic.store(0)
        windowLastNonSilentHostNsAtomic.store(0)
        droppedAnalysisBuffersAtomic.store(0)
    }

    public func onRoutePullReplaced(generation: UInt64) {
        guard generation > 0 else { return }
        let slot = routeSlots[Int(generation & Self.routeSlotMask)]
        slot.firstHostNs.store(0)
        slot.lastHostNs.store(0)
        slot.generation.store(Int64(bitPattern: generation))
    }

    /// Real-time audio-thread entry point: strictly lock-free, wait-free, allocation-free.
    @inline(__always)
    public func ingestOnAudioThread(
        samples: UnsafePointer<Int16>,
        frames: Int,
        format: PCMFormat,
        routeGeneration: UInt64,
        peak: Int32,
        epoch: Int64
    ) {
        let nowHostNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        if producerLastEpoch != epoch {
            producerLastEpoch = epoch
            producerFilled = 0
        }

        // Feed preallocated wait-free SPSC chirp detector directly (zero lock!).
        chirpDetector.ingestOnAudioThread(
            samples: samples,
            frames: frames,
            format: format,
            callbackHostNs: nowHostNs
        )

        // Stamp route-generation and continuity-window host timestamps on non-silent callbacks.
        if peak >= OutputSampleAnalyzer.nonSilentPeakThreshold {
            _ = windowFirstNonSilentHostNsAtomic.compareExchange(expected: 0, desired: Int64(bitPattern: nowHostNs))
            windowLastNonSilentHostNsAtomic.store(Int64(bitPattern: nowHostNs))
            if routeGeneration > 0 {
                let slot = routeSlots[Int(routeGeneration & Self.routeSlotMask)]
                if UInt64(bitPattern: slot.generation.load()) == routeGeneration {
                    _ = slot.firstHostNs.compareExchange(expected: 0, desired: Int64(bitPattern: nowHostNs))
                    slot.lastHostNs.store(Int64(bitPattern: nowHostNs))
                }
            }
        }

        // Fill lock-free 3-slot SPSC FFT buffer for pitch proof.
        let ch = format.channels
        let invScale: Float = 1.0 / 32768.0
        var dest = slotBuffers[producerSlot]
        var filled = producerFilled
        let sr = format.sampleRate > 0 ? format.sampleRate : 48_000.0

        if ch >= 2 {
            var i = 0
            while i < frames {
                let base = i &* ch
                dest[filled] = Float(Int32(samples[base]) &+ Int32(samples[base &+ 1])) * (0.5 * invScale)
                filled &+= 1
                if filled == Self.fftSize {
                    slotSampleRates[producerSlot] = sr
                    slotEpochs[producerSlot] = epoch
                    let prevMailbox = mailbox.exchange(Int32((producerSlot << 1) | 1))
                    if (prevMailbox & 1) != 0 {
                        _ = droppedAnalysisBuffersAtomic.addAndFetch(1)
                    }
                    producerSlot = Int(prevMailbox >> 1)
                    dest = slotBuffers[producerSlot]
                    filled = 0
                }
                i &+= 1
            }
        } else {
            var i = 0
            while i < frames {
                dest[filled] = Float(samples[i]) * invScale
                filled &+= 1
                if filled == Self.fftSize {
                    slotSampleRates[producerSlot] = sr
                    slotEpochs[producerSlot] = epoch
                    let prevMailbox = mailbox.exchange(Int32((producerSlot << 1) | 1))
                    if (prevMailbox & 1) != 0 {
                        _ = droppedAnalysisBuffersAtomic.addAndFetch(1)
                    }
                    producerSlot = Int(prevMailbox >> 1)
                    dest = slotBuffers[producerSlot]
                    filled = 0
                }
                i &+= 1
            }
        }
        producerFilled = filled
    }

    // MARK: - Dominant Pitch (Off-Audio-Thread SPSC Consumer)

    public func computeDominantPitchHz(
        sampleRate fallbackSampleRate: Double? = nil,
        testingMidReadDelayMs: Int = 0
    ) -> Double? {
        guard let fftSetup else { return nil }
        let currentEpoch = windowEpochAtomic.load()
        let fallback = fallbackSampleRate ?? Double(max(8_000, lastSampleRateAtomic.load()))

        return fftLock.withLock {
            let mb = mailbox.load()
            if (mb & 1) != 0 {
                let claimed = mailbox.exchange(Int32((readerSlot << 1) | 0))
                readerSlot = Int(claimed >> 1)

                if testingMidReadDelayMs > 0 {
                    usleep(useconds_t(testingMidReadDelayMs * 1_000))
                }

                let bufEpoch = slotEpochs[readerSlot]
                guard bufEpoch == currentEpoch else {
                    cachedPitchHz = nil
                    cachedPitchEpoch = currentEpoch
                    return nil
                }

                let sr = slotSampleRates[readerSlot] > 0 ? slotSampleRates[readerSlot] : fallback
                let bufPtr = slotBuffers[readerSlot]

                var sumSq: Float = 0
                vDSP_svesq(bufPtr, 1, &sumSq, vDSP_Length(Self.fftSize))
                let rms = sqrt(sumSq / Float(Self.fftSize))
                guard rms > 0.002 else {
                    cachedPitchHz = nil
                    cachedPitchEpoch = currentEpoch
                    return nil
                }

                var windowed = [Float](repeating: 0, count: Self.fftSize)
                vDSP_vmul(bufPtr, 1, hannWindow, 1, &windowed, 1, vDSP_Length(Self.fftSize))

                let halfN = Self.fftSize / 2
                var real = [Float](repeating: 0, count: halfN)
                var imag = [Float](repeating: 0, count: halfN)

                real.withUnsafeMutableBufferPointer { rBuf in
                    imag.withUnsafeMutableBufferPointer { iBuf in
                        var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                        windowed.withUnsafeBufferPointer { wBuf in
                            wBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cPtr in
                                vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, vDSP_Length(12), FFTDirection(FFT_FORWARD))
                    }
                }

                let minBin = max(2, Int((50.0 * Double(Self.fftSize) / sr).rounded(.down)))
                let maxBin = min(halfN - 2, Int((8_000.0 * Double(Self.fftSize) / sr).rounded(.up)))
                guard minBin < maxBin else {
                    cachedPitchHz = nil
                    cachedPitchEpoch = currentEpoch
                    return nil
                }

                var bestBin = minBin
                var bestMagSq: Float = -1
                for k in minBin...maxBin {
                    let magSq = real[k] * real[k] + imag[k] * imag[k]
                    if magSq > bestMagSq {
                        bestMagSq = magSq
                        bestBin = k
                    }
                }
                guard bestMagSq > 1e-6 else {
                    cachedPitchHz = nil
                    cachedPitchEpoch = currentEpoch
                    return nil
                }

                let mPrev = max(1e-12, Double(real[bestBin - 1] * real[bestBin - 1] + imag[bestBin - 1] * imag[bestBin - 1]))
                let mPeak = max(1e-12, Double(bestMagSq))
                let mNext = max(1e-12, Double(real[bestBin + 1] * real[bestBin + 1] + imag[bestBin + 1] * imag[bestBin + 1]))

                let alpha = 0.5 * log(mPrev)
                let beta = 0.5 * log(mPeak)
                let gamma = 0.5 * log(mNext)
                let denom = alpha - 2.0 * beta + gamma
                let delta: Double
                if abs(denom) > 1e-12 {
                    delta = max(-0.5, min(0.5, 0.5 * (alpha - gamma) / denom))
                } else {
                    delta = 0
                }

                let refinedBin = Double(bestBin) + delta
                let pitch = refinedBin * sr / Double(Self.fftSize)
                cachedPitchHz = pitch
                cachedPitchEpoch = currentEpoch
                return pitch
            }

            if cachedPitchEpoch == currentEpoch {
                return cachedPitchHz
            }
            return nil
        }
    }
}
#endif
