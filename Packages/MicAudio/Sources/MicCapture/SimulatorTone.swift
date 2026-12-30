// SPDX-License-Identifier: MIT

#if MICLINK_SIMULATOR_TONE
#if !DEBUG
#error("MICLINK_SIMULATOR_TONE is allowed in DEBUG builds only and cannot be compiled into a release build.")
#endif
#if !targetEnvironment(simulator)
#error("MICLINK_SIMULATOR_TONE is allowed on iOS Simulator builds only.")
#endif
#endif

#if DEBUG && targetEnvironment(simulator)
import CMicCaptureRT
import Darwin
import Foundation
import MicLinkCore
import os

/// Debug iOS Simulator signal mode (continuous 440 Hz tone vs uniquely spaced distinct chirps).
public enum SimulatorSignalMode: String, Equatable, Sendable {
    case tone440Hz = "tone"
    case distinctChirps = "chirp"
}

/// Host-monotonic timestamp recorded at the exact generated onset of each distinct simulator chirp.
public struct SimulatorChirpEvent: Equatable, Sendable {
    public let index: Int
    public let templateID: Int
    public let onsetHostNs: UInt64
    public let sampleRate: Double
    public let offsetInBuffer: Int
    public let framesInBuffer: Int

    public init(
        index: Int,
        templateID: Int,
        onsetHostNs: UInt64,
        sampleRate: Double,
        offsetInBuffer: Int,
        framesInBuffer: Int
    ) {
        self.index = index
        self.templateID = templateID
        self.onsetHostNs = onsetHostNs
        self.sampleRate = sampleRate
        self.offsetInBuffer = offsetInBuffer
        self.framesInBuffer = framesInBuffer
    }
}

/// Precomputed orthogonal 40 ms FM chirp templates at 48 kHz (1,920 samples each) shared between
/// the Debug Simulator chirp generator and test verifiers.
public enum SimulatorChirpTemplates {
    public static let sampleRate: Double = 48_000.0
    public static let durationSamples: Int = 1_920 // 40 ms
    public static let fadeSamples: Int = 96 // 2 ms raised-cosine taper
    public static let amplitude: Double = 12_000.0 // ~ -11.7 dBFS peak
    public static let templateFrequenciesHz: [(Double, Double)] = [
        (500.0, 3_000.0),
        (3_000.0, 500.0),
        (700.0, 3_700.0),
        (3_700.0, 700.0),
    ]
    /// Uniquely spaced inter-onset intervals in 10 ms (480-sample) blocks: 1.20 s ... 1.70 s.
    public static let spacingBlocks: [Int] = [120, 145, 170, 130, 160, 135, 155, 125, 165, 140]
    public static let firstChirpBlock: Int = 20 // 200 ms after chirp mode starts -> first-second measurement

    public static func generateInt16Templates(sampleRate: Double = SimulatorChirpTemplates.sampleRate) -> [[Int16]] {
        let count = max(1, Int((Double(durationSamples) * sampleRate / Self.sampleRate).rounded()))
        let fade = max(1, Int((Double(fadeSamples) * sampleRate / Self.sampleRate).rounded()))
        let totalDurationSec = Double(count) / sampleRate
        return templateFrequenciesHz.map { (f0, f1) in
            var out = [Int16](repeating: 0, count: count)
            for n in 0..<count {
                let t = Double(n) / sampleRate
                let phase = 2.0 * Double.pi * (f0 * t + 0.5 * (f1 - f0) * t * t / totalDurationSec)
                let env: Double
                if n < fade {
                    env = 0.5 * (1.0 - cos(Double.pi * Double(n) / Double(fade)))
                } else if n >= count - fade {
                    env = 0.5 * (1.0 - cos(Double.pi * Double(count - 1 - n) / Double(fade)))
                } else {
                    env = 1.0
                }
                out[n] = Int16(clamping: Int(llround(sin(phase) * env * amplitude)))
            }
            return out
        }
    }
}

/// Lock-free, allocation-free SPSC control + chirp-event transport for `SimulatorToneRunner`.
/// `toneQueue` (single producer) NEVER acquires any lock or mutates Swift COW arrays.
internal final class SimulatorSignalControl: @unchecked Sendable {
    static let shared = SimulatorSignalControl()

    private static let ringCapacity = 512
    private static let ringMask = 511

    private struct RingSlot {
        var generation: UInt64 = 0
        var event: SimulatorChirpEvent = SimulatorChirpEvent(
            index: 0,
            templateID: 0,
            onsetHostNs: 0,
            sampleRate: 48_000.0,
            offsetInBuffer: 0,
            framesInBuffer: 480
        )
    }

    private final class AtomicInt64Box: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<Int64>
        init(_ initial: Int64) {
            ptr = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
            ptr.initialize(to: initial)
        }
        deinit { ptr.deallocate() }
        @inline(__always) func load() -> Int64 { OSAtomicAdd64Barrier(0, ptr) }
        @inline(__always) func store(_ value: Int64) {
            while true {
                let cur = load()
                if OSAtomicCompareAndSwap64Barrier(cur, value, ptr) { return }
            }
        }
        @inline(__always) func addAndFetch(_ delta: Int64) -> Int64 {
            OSAtomicAdd64Barrier(delta, ptr)
        }
    }

    // Packed 64-bit word: (generation << 2) | modeBits (0 = tone440Hz, 1 = distinctChirps).
    private let modeGenWord: AtomicInt64Box
    private let jitterBurstBlocksAtomic = AtomicInt64Box(0)
    private let ring: UnsafeMutablePointer<RingSlot>
    private let writeIndex = AtomicInt64Box(0)
    private let readIndex = AtomicInt64Box(0)
    private let droppedEventsAtomic = AtomicInt64Box(0)

    // Reader-only state (NEVER touched by `toneQueue`).
    private let readerLock = NSLock()
    private var readerGeneration: UInt64 = 1
    private var drainedEvents: [SimulatorChirpEvent] = []

    private init() {
        let initialModeBits: UInt64 = (ProcessInfo.processInfo.environment["MICLINK_SIMULATOR_CHIRP"] == "1") ? 1 : 0
        self.modeGenWord = AtomicInt64Box(Int64(bitPattern: (UInt64(1) << 2) | initialModeBits))
        self.ring = UnsafeMutablePointer<RingSlot>.allocate(capacity: Self.ringCapacity)
        self.ring.initialize(repeating: RingSlot(), count: Self.ringCapacity)
        self.drainedEvents.reserveCapacity(512)
    }

    deinit {
        ring.deinitialize(count: Self.ringCapacity)
        ring.deallocate()
    }

    private static func decode(_ raw: Int64) -> (mode: SimulatorSignalMode, generation: UInt64) {
        let bits = UInt64(bitPattern: raw)
        let mode: SimulatorSignalMode = (bits & 0x3) == 1 ? .distinctChirps : .tone440Hz
        let gen = bits >> 2
        return (mode, gen)
    }

    private static func encode(mode: SimulatorSignalMode, generation: UInt64) -> Int64 {
        let modeBits: UInt64 = (mode == .distinctChirps) ? 1 : 0
        return Int64(bitPattern: (generation << 2) | modeBits)
    }

    var mode: SimulatorSignalMode {
        Self.decode(modeGenWord.load()).mode
    }

    var droppedEvents: UInt64 {
        UInt64(max(0, droppedEventsAtomic.load()))
    }

    var jitterBurstBlocks: Int {
        Int(max(0, min(12, jitterBurstBlocksAtomic.load())))
    }

    func setJitterBurstBlocks(_ blocks: Int) {
        jitterBurstBlocksAtomic.store(Int64(max(0, min(12, blocks))))
    }

    /// Wait-free, lock-free read called on `toneQueue`.
    @inline(__always)
    func modeAndGeneration() -> (mode: SimulatorSignalMode, generation: UInt64) {
        Self.decode(modeGenWord.load())
    }

    func setMode(_ mode: SimulatorSignalMode) {
        readerLock.lock()
        defer { readerLock.unlock() }
        if mode == .distinctChirps {
            let nextGen = readerGeneration &+ 1
            readerGeneration = nextGen
            drainedEvents.removeAll(keepingCapacity: true)
            droppedEventsAtomic.store(0)
            modeGenWord.store(Self.encode(mode: mode, generation: nextGen))
            drainLocked(expectedGeneration: nextGen)
        } else {
            // Preserve recorded chirp events when switching back to tone so callers can flush
            // in-flight receiver detections before snapshotting generated events.
            drainLocked(expectedGeneration: readerGeneration)
            modeGenWord.store(Self.encode(mode: mode, generation: readerGeneration))
        }
    }

    func resetEvents() {
        readerLock.lock()
        defer { readerLock.unlock() }
        let curMode = Self.decode(modeGenWord.load()).mode
        let nextGen = readerGeneration &+ 1
        readerGeneration = nextGen
        drainedEvents.removeAll(keepingCapacity: true)
        droppedEventsAtomic.store(0)
        modeGenWord.store(Self.encode(mode: curMode, generation: nextGen))
        drainLocked(expectedGeneration: nextGen)
    }

    /// Strictly lock-free, allocation-free SPSC producer entry called ONLY on `toneQueue`.
    @inline(__always)
    func recordChirp(_ event: SimulatorChirpEvent, generation: UInt64) {
        let w = writeIndex.load()
        let r = readIndex.load()
        guard (w &- r) < Int64(Self.ringCapacity) else {
            _ = droppedEventsAtomic.addAndFetch(1)
            return
        }
        let idx = Int(w & Int64(Self.ringMask))
        ring[idx] = RingSlot(generation: generation, event: event)
        writeIndex.store(w &+ 1)
    }

    func eventsSnapshot() -> [SimulatorChirpEvent] {
        readerLock.lock()
        defer { readerLock.unlock() }
        drainLocked(expectedGeneration: readerGeneration)
        return drainedEvents
    }

    private func drainLocked(expectedGeneration: UInt64) {
        var r = readIndex.load()
        let w = writeIndex.load()
        while r < w {
            let slot = ring[Int(r & Int64(Self.ringMask))]
            if slot.generation == expectedGeneration {
                if drainedEvents.count >= 512 {
                    drainedEvents.removeFirst(drainedEvents.count - 511)
                }
                drainedEvents.append(slot.event)
            }
            r &+= 1
            readIndex.store(r)
        }
    }
}

/// Pure in-memory session controller for the Debug iOS Simulator 440 Hz tone / chirp source.
/// Never touches AVAudioSession, AVAudioApplication, or microphone permissions.
final class SimulatorToneSessionController: AudioSessionControlling {
    static let defaultSampleRate: Double = 48_000
    static let defaultFramesPerCallback: Int = 480
    static let defaultIOBufferDurationSeconds: Double = Double(defaultFramesPerCallback) / defaultSampleRate

    let sampleRate: Double
    let ioBufferDurationSeconds: Double
    let inputLatencySeconds: Double
    private var voiceProcessingActive = false

    init(
        sampleRate: Double = SimulatorToneSessionController.defaultSampleRate,
        ioBufferDurationSeconds: Double = SimulatorToneSessionController.defaultIOBufferDurationSeconds,
        inputLatencySeconds: Double = 0.0
    ) {
        self.sampleRate = sampleRate
        self.ioBufferDurationSeconds = ioBufferDurationSeconds
        self.inputLatencySeconds = inputLatencySeconds
    }

    var recordPermissionDenied: Bool { false }
    var isInputAvailable: Bool { true }
    var isSystemInputMuted: Bool { false }
    var currentSampleRate: Double { sampleRate }
    var currentIOBufferDurationSeconds: Double { ioBufferDurationSeconds }
    var currentInputLatencySeconds: Double { inputLatencySeconds }
    var isOtherAudioPlaying: Bool { false }
    var currentInputDescription: String { "Simulator Tone (440 Hz)" }
    var preferredInputSuppressedCount: Int { 0 }

    @discardableResult
    func configure(
        settings: CaptureSettings,
        activate: Bool,
        now: Double
    ) throws -> (voiceProcessingActive: Bool, sampleRate: Double) {
        voiceProcessingActive = settings.voiceProcessing.isEnabled
        return (voiceProcessingActive, sampleRate)
    }

    @discardableResult
    func applyPreferredInput(
        settings: CaptureSettings,
        voiceProcessingActive: Bool,
        isTopologyChange: Bool,
        now: Double
    ) -> Bool {
        false
    }

    func guardCategory(
        settings: CaptureSettings,
        voiceProcessingActive: Bool,
        now: Double
    ) -> CategoryGuardOutcome {
        .unchanged
    }

    func snapshot(trigger: String) -> AudioSessionSnapshot {
        AudioSessionSnapshot(
            timestamp: Date(),
            trigger: trigger,
            category: "playAndRecord",
            mode: voiceProcessingActive ? "voiceChat" : "default",
            options: ["mixWithOthers", "defaultToSpeaker", "allowBluetoothA2DP"],
            inputPort: currentInputDescription,
            outputPort: "None",
            sampleRate: sampleRate,
            ioBufferDurationSeconds: ioBufferDurationSeconds,
            channelCount: 1
        )
    }

    func deactivate() {}

    func resetAfterMediaServicesReset() {
        voiceProcessingActive = false
    }
}

/// Synthetic 440 Hz sine-wave (or Debug chirp sequence) capture runner for Debug iOS Simulator builds.
/// Feeds the exact same `CMicCaptureRT` callback path (`mic_rt_process_samples`) at real-time cadence
/// with pre-allocated memory and no locks or allocations per callback, and never opens a microphone.
final class SimulatorToneRunner: AudioUnitRunning {
    static let toneFrequencyHz: Double = 440.0
    static let defaultAmplitude: Double = 8_192.0 // ~ -15 dBFS RMS
    static let defaultFramesPerCallback: Int = SimulatorToneSessionController.defaultFramesPerCallback

    private let toneQueue = DispatchQueue(label: "do.claude.skymic.simulator-tone", qos: .userInteractive)
    private let toneQueueKey = DispatchSpecificKey<UInt8>()
    private let framesPerCallback: Int
    private let toneFrequencyHz: Double
    private let amplitude: Double
    private let unitLatencySeconds: Double

    private var timer: DispatchSourceTimer?
    private var sampleBuffer: UnsafeMutableBufferPointer<Int16>?
    private var jitterRingSamples: UnsafeMutableBufferPointer<Int16>?
    private var jitterRingHostTimes: UnsafeMutableBufferPointer<UInt64>?
    private var jitterRingCount: Int = 0
    private var jitterBlockCounter: Int = 0
    private var jitterHoldRemaining: Int = 0
    private var jitterPatternIndex: Int = 0
    private var phase: Double = 0.0
    private var cancelled = false

    // Chirp-mode state owned exclusively by `toneQueue`.
    private var chirpTemplates: [[Int16]] = []
    private var observedSignalGeneration: UInt64 = 0
    private var chirpBlockCounter: Int = 0
    private var nextChirpStartBlock: Int = SimulatorChirpTemplates.firstChirpBlock
    private var nextChirpIndex: Int = 0
    private var activeChirpTemplateID: Int?
    private var activeChirpOffset: Int = 0

    private(set) var isActive: Bool = false
    private(set) var lastDiagnostics: AudioUnitDiagnostics?
    var onMaxFramesPerSliceChanged: (@Sendable (UInt32) -> Void)?

    init(
        framesPerCallback: Int = SimulatorToneRunner.defaultFramesPerCallback,
        toneFrequencyHz: Double = SimulatorToneRunner.toneFrequencyHz,
        amplitude: Double = SimulatorToneRunner.defaultAmplitude,
        unitLatencySeconds: Double = 0.0
    ) {
        self.framesPerCallback = max(1, framesPerCallback)
        self.toneFrequencyHz = toneFrequencyHz
        self.amplitude = amplitude
        self.unitLatencySeconds = max(0.0, unitLatencySeconds)
        toneQueue.setSpecific(key: toneQueueKey, value: 1)
    }

    deinit {
        let wasActive = isActive
        stopTimerAndFreeBufferSync()
        isActive = false
        if wasActive {
            CaptureResourceAccounting.shared.unitDidStop()
        }
    }

    func start(
        useVoiceProcessing: Bool,
        sampleRate: Double,
        rtState: MicRTStateRef,
        onWillStart: (_ format: PCMFormat, _ unitLatencySeconds: Double, _ onDevice: Bool) -> Bool,
        onWillStopBeforeCleanup: () -> Void
    ) throws -> AudioUnitStartOutcome {
        stop(rtState: rtState)

        let rate = sampleRate > 0 ? sampleRate : SimulatorToneSessionController.defaultSampleRate
        let maxCapacity = Int(mic_rt_buffer_capacity_frames(rtState))
        let frames = min(framesPerCallback, max(1, maxCapacity))
        let unitFormat = PCMFormat(sampleRate: rate, channels: 1)

        guard mic_rt_set_format(rtState, rate, 1) else {
            throw AudioUnitRunnerError.unsupportedStreamFormat("Simulator tone rejected format at \(rate) Hz.")
        }

        let shouldProceed = onWillStart(unitFormat, unitLatencySeconds, false)
        guard shouldProceed else {
            onWillStopBeforeCleanup()
            mic_rt_detach_unit(rtState)
            return .cancelledBeforeStart
        }

        let buffer = UnsafeMutableBufferPointer<Int16>.allocate(capacity: frames)
        buffer.initialize(repeating: 0)
        guard let baseAddress = buffer.baseAddress else {
            buffer.deallocate()
            onWillStopBeforeCleanup()
            mic_rt_detach_unit(rtState)
            throw MicrophoneCaptureError.realTimeAllocationFailed
        }
        let maxBurstSlots = 16
        let jitterSamples = UnsafeMutableBufferPointer<Int16>.allocate(capacity: maxBurstSlots * frames)
        jitterSamples.initialize(repeating: 0)
        let jitterHosts = UnsafeMutableBufferPointer<UInt64>.allocate(capacity: maxBurstSlots)
        jitterHosts.initialize(repeating: 0)
        guard let jitterSamplesBase = jitterSamples.baseAddress,
              let jitterHostsBase = jitterHosts.baseAddress
        else {
            jitterSamples.deallocate()
            jitterHosts.deallocate()
            buffer.deallocate()
            onWillStopBeforeCleanup()
            mic_rt_detach_unit(rtState)
            throw MicrophoneCaptureError.realTimeAllocationFailed
        }

        let intervalSeconds = Double(frames) / rate
        let phaseStep = (2.0 * Double.pi * toneFrequencyHz) / rate
        let twoPi = 2.0 * Double.pi
        let amp = amplitude
        let precomputedChirps = SimulatorChirpTemplates.generateInt16Templates(sampleRate: rate)

        let diagnostics = AudioUnitDiagnostics(
            useVoiceProcessing: useVoiceProcessing,
            outputBusEnabled: false,
            silentOutputConfigured: false,
            silentOutputCallbackCount: 0,
            sessionSilentOutputCallbackCount: 0,
            requestedMaxFramesPerSlice: UInt32(frames),
            maxFramesPerSliceSetStatus: 0,
            effectiveMaxFramesPerSlice: UInt32(frames)
        )

        toneQueue.sync {
            self.cancelled = false
            self.phase = 0.0
            self.sampleBuffer = buffer
            self.jitterRingSamples = jitterSamples
            self.jitterRingHostTimes = jitterHosts
            self.jitterRingCount = 0
            self.jitterBlockCounter = 0
            self.jitterHoldRemaining = 0
            self.jitterPatternIndex = 0
            self.chirpTemplates = precomputedChirps
            self.observedSignalGeneration = 0
            self.chirpBlockCounter = 0
            self.nextChirpStartBlock = SimulatorChirpTemplates.firstChirpBlock
            self.nextChirpIndex = 0
            self.activeChirpTemplateID = nil
            self.activeChirpOffset = 0

            let source = DispatchSource.makeTimerSource(flags: .strict, queue: toneQueue)
            source.schedule(deadline: .now(), repeating: intervalSeconds, leeway: .milliseconds(1))
            source.setEventHandler { [weak self] in
                guard let self, !self.cancelled else { return }
                let (mode, sigGen) = SimulatorSignalControl.shared.modeAndGeneration()
                if sigGen != self.observedSignalGeneration {
                    self.observedSignalGeneration = sigGen
                    self.chirpBlockCounter = 0
                    self.nextChirpStartBlock = SimulatorChirpTemplates.firstChirpBlock
                    self.nextChirpIndex = 0
                    self.activeChirpTemplateID = nil
                    self.activeChirpOffset = 0
                }

                var emittedChirpOnset: (index: Int, templateID: Int, offset: Int)? = nil
                switch mode {
                case .tone440Hz:
                    var currentPhase = self.phase
                    for i in 0..<frames {
                        let sample = Int16(clamping: Int(llround(sin(currentPhase) * amp)))
                        baseAddress[i] = sample
                        currentPhase += phaseStep
                        if currentPhase >= twoPi {
                            currentPhase -= twoPi
                        }
                    }
                    self.phase = currentPhase

                case .distinctChirps:
                    if self.activeChirpTemplateID == nil && self.chirpBlockCounter >= self.nextChirpStartBlock {
                        let idx = self.nextChirpIndex
                        let tid = idx % self.chirpTemplates.count
                        self.activeChirpTemplateID = tid
                        self.activeChirpOffset = 0
                        emittedChirpOnset = (idx, tid, 0)
                        let spacing = SimulatorChirpTemplates.spacingBlocks[idx % SimulatorChirpTemplates.spacingBlocks.count]
                        self.nextChirpStartBlock = self.chirpBlockCounter + spacing
                        self.nextChirpIndex = idx + 1
                    }

                    if let tid = self.activeChirpTemplateID {
                        let tmpl = self.chirpTemplates[tid]
                        let remaining = tmpl.count - self.activeChirpOffset
                        let copyCount = min(frames, max(0, remaining))
                        for i in 0..<copyCount {
                            baseAddress[i] = tmpl[self.activeChirpOffset + i]
                        }
                        if copyCount < frames {
                            for i in copyCount..<frames {
                                baseAddress[i] = 0
                            }
                        }
                        self.activeChirpOffset += copyCount
                        if self.activeChirpOffset >= tmpl.count {
                            self.activeChirpTemplateID = nil
                            self.activeChirpOffset = 0
                        }
                    } else {
                        for i in 0..<frames {
                            baseAddress[i] = 0
                        }
                    }
                    self.chirpBlockCounter += 1
                }

                let hostTime = mach_absolute_time()
                let onsetBaseHostNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                let nowNs = mic_rt_now_ns(rtState)
                if let onset = emittedChirpOnset {
                    let sampleOffsetNs = UInt64(llround(Double(onset.offset) * 1_000_000_000.0 / rate))
                    SimulatorSignalControl.shared.recordChirp(
                        SimulatorChirpEvent(
                            index: onset.index,
                            templateID: onset.templateID,
                            onsetHostNs: onsetBaseHostNs &+ sampleOffsetNs,
                            sampleRate: rate,
                            offsetInBuffer: onset.offset,
                            framesInBuffer: frames
                        ),
                        generation: sigGen
                    )
                }
                let burstTarget = SimulatorSignalControl.shared.jitterBurstBlocks
                if burstTarget <= 0 {
                    if self.jitterRingCount > 0 {
                        for k in 0..<self.jitterRingCount {
                            let slotPtr = jitterSamplesBase.advanced(by: k * frames)
                            mic_rt_process_samples(rtState, slotPtr, UInt32(frames), jitterHostsBase[k], nowNs)
                        }
                        self.jitterRingCount = 0
                    }
                    self.jitterHoldRemaining = 0
                    self.jitterBlockCounter = 0
                    mic_rt_process_samples(rtState, baseAddress, UInt32(frames), hostTime, nowNs)
                } else {
                    self.jitterBlockCounter &+= 1
                    if self.jitterHoldRemaining == 0 && (self.jitterBlockCounter % 35 == 0) {
                        let deltas = [-2, 0, 2, -1, 1]
                        let delta = deltas[self.jitterPatternIndex % deltas.count]
                        self.jitterPatternIndex &+= 1
                        self.jitterHoldRemaining = max(2, min(maxBurstSlots - 1, burstTarget + delta))
                    }
                    if self.jitterHoldRemaining > 0 && self.jitterRingCount < (maxBurstSlots - 1) {
                        let dst = jitterSamplesBase.advanced(by: self.jitterRingCount * frames)
                        memcpy(dst, baseAddress, frames * MemoryLayout<Int16>.size)
                        jitterHostsBase[self.jitterRingCount] = hostTime
                        self.jitterRingCount += 1
                        self.jitterHoldRemaining -= 1
                    } else {
                        if self.jitterRingCount > 0 {
                            for k in 0..<self.jitterRingCount {
                                let slotPtr = jitterSamplesBase.advanced(by: k * frames)
                                mic_rt_process_samples(rtState, slotPtr, UInt32(frames), jitterHostsBase[k], nowNs)
                            }
                            self.jitterRingCount = 0
                        }
                        self.jitterHoldRemaining = 0
                        mic_rt_process_samples(rtState, baseAddress, UInt32(frames), hostTime, nowNs)
                    }
                }
            }
            self.timer = source
            source.resume()
        }

        isActive = true
        CaptureResourceAccounting.shared.unitDidStart()
        lastDiagnostics = diagnostics

        return .started(
            AudioUnitStartResult(
                format: unitFormat,
                diagnostics: diagnostics
            )
        )
    }

    func stop(rtState: MicRTStateRef) {
        let wasActive = isActive
        guard wasActive || timer != nil || sampleBuffer != nil else { return }
        stopTimerAndFreeBufferSync()
        isActive = false
        mic_rt_detach_unit(rtState)
        if wasActive {
            CaptureResourceAccounting.shared.unitDidStop()
        }
    }

    func abandon(rtState: MicRTStateRef) {
        let wasActive = isActive
        guard wasActive || timer != nil || sampleBuffer != nil else { return }
        stopTimerAndFreeBufferSync()
        isActive = false
        lastDiagnostics = nil
        mic_rt_detach_unit(rtState)
        if wasActive {
            CaptureResourceAccounting.shared.unitDidStop()
        }
    }

    private func stopTimerAndFreeBufferSync() {
        let cleanup = {
            self.cancelled = true
            self.timer?.cancel()
            self.timer = nil
            if let buf = self.sampleBuffer {
                buf.deallocate()
                self.sampleBuffer = nil
            }
            if let jBuf = self.jitterRingSamples {
                jBuf.deallocate()
                self.jitterRingSamples = nil
            }
            if let jHost = self.jitterRingHostTimes {
                jHost.deallocate()
                self.jitterRingHostTimes = nil
            }
            self.jitterRingCount = 0
        }
        if DispatchQueue.getSpecific(key: toneQueueKey) != nil {
            cleanup()
        } else {
            toneQueue.sync(execute: cleanup)
        }
    }
}
#endif
