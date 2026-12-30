// SPDX-License-Identifier: MIT

import AudioToolbox
import Darwin
import LiveKitWebRTC
import MicLinkCore
import os
import XCTest
@testable import MicLinkRTC

private var isCIEnvironment: Bool {
    ProcessInfo.processInfo.environment["CI"]?.lowercased() == "true"
}

private func waitUntil(
    timeout: TimeInterval = 10.0,
    pollIntervalUs: useconds_t = 2_000,
    _ condition: () -> Bool
) -> Bool {
    let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000.0)
    while !condition() {
        if DispatchTime.now().uptimeNanoseconds >= deadlineNs {
            return condition()
        }
        usleep(pollIntervalUs)
    }
    return true
}

// MARK: - Darwin thread-local real-time allocation detector (zero-allocation proof)

private let rtAllocZoneKey: pthread_key_t = {
    var key: pthread_key_t = 0
    pthread_key_create(&key, nil)
    return key
}()

private typealias MallocLoggerFn = @convention(c) (
    UInt32, UInt, UInt, UInt, UInt, UInt32
) -> Void

@_silgen_name("malloc_logger")
private nonisolated(unsafe) var darwinMallocLogger: MallocLoggerFn?

private final class ThreadLocalAllocCounter: @unchecked Sendable {
    var count: Int64 = 0
    var firstType: UInt32 = 0
    var firstSize: UInt = 0
    var capturedStack: Bool = false
    var stackAddrs = [UnsafeMutableRawPointer?](repeating: nil, count: 16)
    var stackDepth: Int32 = 0
}

private let rtAllocLoggerCallback: MallocLoggerFn = { type, arg1, arg2, arg3, _, _ in
    // Track malloc (2), calloc/realloc (4), free (8) flags on the tagged RT thread only.
    guard let raw = pthread_getspecific(rtAllocZoneKey) else { return }
    let counter = Unmanaged<ThreadLocalAllocCounter>.fromOpaque(raw).takeUnretainedValue()
    if (type & 0x06) != 0 {
        counter.count &+= 1
        if !counter.capturedStack {
            counter.capturedStack = true
            counter.firstType = type
            counter.firstSize = arg2
            counter.stackDepth = counter.stackAddrs.withUnsafeMutableBufferPointer { buf in
                backtrace(buf.baseAddress!, Int32(buf.count))
            }
        }
    }
}

private func countHeapAllocationsOnCurrentThread(_ body: () -> Void) -> Int64 {
    let counter = ThreadLocalAllocCounter()
    let prevLogger = darwinMallocLogger
    let ptr = Unmanaged.passUnretained(counter).toOpaque()
    pthread_setspecific(rtAllocZoneKey, ptr)
    darwinMallocLogger = rtAllocLoggerCallback
    body()
    darwinMallocLogger = prevLogger
    pthread_setspecific(rtAllocZoneKey, nil)
    if counter.capturedStack {
        print("FIRST_ALLOC type=0x\(String(counter.firstType, radix: 16)) size=\(counter.firstSize)")
        counter.stackAddrs.withUnsafeMutableBufferPointer { buf in
            if let syms = backtrace_symbols(buf.baseAddress!, counter.stackDepth) {
                for i in 0..<Int(counter.stackDepth) {
                    if let s = syms[i] { print("  [\(i)] \(String(cString: s))") }
                }
                free(syms)
            }
        }
    }
    return counter.count
}

private struct CallbackDeadlineTracker {
    let sampleRate: Double
    var maxDurationUs: Double = 0
    var worstRatio: Double = 0
    var worstDurationUs: Double = 0
    var worstDeadlineUs: Double = 0
    var worstFrames: Int = 0
    var overrunCount: Int = 0

    @inline(__always)
    mutating func record(durationUs: Double, frames: Int) {
        let deadlineUs = (Double(frames) / sampleRate) * 1_000_000.0
        if durationUs > maxDurationUs {
            maxDurationUs = durationUs
        }
        let ratio = deadlineUs > 0 ? (durationUs / deadlineUs) : Double.infinity
        if ratio > worstRatio {
            worstRatio = ratio
            worstDurationUs = durationUs
            worstDeadlineUs = deadlineUs
            worstFrames = frames
        }
        if durationUs > deadlineUs {
            overrunCount &+= 1
        }
    }
}

// MARK: - Shared synthetic capture and playout test doubles

final class SyntheticCaptureStream: AudioCaptureStream, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let sinkLease = RTQuiescableLease()
    private var activeSink: CaptureSink?

    private struct State: @unchecked Sendable {
        var timing: StreamTiming = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.01, latency: 0.005)
        var state: CaptureState = .off
        var muted: Bool = false
        var onState: (@MainActor (CaptureState) -> Void)?
        var onFormatChange: (@Sendable (PCMFormat) -> Void)?
        var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
        var startCallCount: Int = 0
        var stopCallCount: Int = 0
        var replaceSinkCallCount: Int = 0
        var runningThread: Thread?
        var stopRequested: Bool = false
        var doneSemaphore: DispatchSemaphore?
        var frameSizeSequence: [Int] = [480]
    }

    var format: PCMFormat { lock.withLock { $0.timing.format } }
    var timing: StreamTiming { lock.withLock { $0.timing } }
    var state: CaptureState { lock.withLock { $0.state } }
    var onState: (@MainActor (CaptureState) -> Void)? {
        get { lock.withLockUnchecked { $0.onState } }
        set { lock.withLockUnchecked { $0.onState = newValue } }
    }
    var onFormatChange: (@Sendable (PCMFormat) -> Void)? {
        get { lock.withLock { $0.onFormatChange } }
        set { lock.withLock { $0.onFormatChange = newValue } }
    }
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
        get { lock.withLock { $0.onStreamEvent } }
        set { lock.withLock { $0.onStreamEvent = newValue } }
    }
    var sink: CaptureSink? {
        get { activeSink }
        set { replaceSink(newValue) }
    }
    var muted: Bool {
        get { lock.withLock { $0.muted } }
        set { lock.withLock { $0.muted = newValue } }
    }
    var levelDBFS: Float { -12.0 }
    var categoryGuardCount: Int { 0 }

    var startCallCount: Int { lock.withLock { $0.startCallCount } }
    var stopCallCount: Int { lock.withLock { $0.stopCallCount } }
    var replaceSinkCallCount: Int { lock.withLock { $0.replaceSinkCallCount } }

    func setFrameSizeSequence(_ sizes: [Int]) {
        lock.withLock { $0.frameSizeSequence = sizes.isEmpty ? [480] : sizes }
    }

    func updateTiming(_ newTiming: StreamTiming) {
        lock.withLock { $0.timing = newTiming }
    }

    /// Quiescent `replaceSink`: returns only when the previous sink can no longer be invoked.
    func replaceSink(_ sink: CaptureSink?) {
        sinkLease.deactivateAndQuiesce()
        activeSink = sink
        lock.withLock { $0.replaceSinkCallCount += 1 }
        if sink != nil {
            sinkLease.activate()
        }
    }

    func start(_ settings: CaptureSettings) throws {
        lock.withLock {
            $0.startCallCount += 1
            $0.state = .running
        }
        startSyntheticToneThread()
    }

    func apply(_ settings: CaptureSettings) {}
    func retryNow() {}

    func stop() {
        lock.withLock {
            $0.stopCallCount += 1
            $0.state = .off
        }
        stopSyntheticToneThread()
    }

    /// Starts a synthetic 440 Hz sine-wave generator thread (zero microphone access).
    func startSyntheticToneThread(timing: StreamTiming? = nil) {
        stopSyntheticToneThread()
        let effectiveTiming: StreamTiming
        if let timing {
            lock.withLock { $0.timing = timing }
            effectiveTiming = timing
        } else {
            effectiveTiming = lock.withLock { $0.timing }
        }
        let cb = lock.withLock { $0.onStreamEvent }
        cb?(.willStart(effectiveTiming, onDevice: true))

        let done = DispatchSemaphore(value: 0)
        lock.withLock {
            $0.stopRequested = false
            $0.doneSemaphore = done
            $0.state = .running
        }

        let thread = Thread { [self] in
            defer { done.signal() }
            let fmt = effectiveTiming.format
            let maxFrames = 1024
            let pcm = UnsafeMutablePointer<Int16>.allocate(capacity: maxFrames * max(1, fmt.channels))
            defer { pcm.deallocate() }

            var phase: Double = 0
            let phaseStep = 2.0 * Double.pi * 440.0 / fmt.sampleRate
            var idx = 0
            var nextDeadline = DispatchTime.now().uptimeNanoseconds

            while !self.lock.withLock({ $0.stopRequested }) {
                let sizes = self.lock.withLock { $0.frameSizeSequence }
                let frames = min(maxFrames, max(16, sizes[idx % sizes.count]))
                idx &+= 1
                let isMuted = self.lock.withLock { $0.muted }

                for f in 0..<frames {
                    let sample: Int16 = isMuted ? 0 : Int16(12_000.0 * sin(phase))
                    phase += phaseStep
                    if phase > 2.0 * Double.pi { phase -= 2.0 * Double.pi }
                    for ch in 0..<fmt.channels {
                        pcm[f * fmt.channels + ch] = sample
                    }
                }

                let periodNs = UInt64(Double(frames) / fmt.sampleRate * 1_000_000_000.0)
                nextDeadline &+= periodNs
                let now = DispatchTime.now().uptimeNanoseconds
                if nextDeadline > now {
                    let sleepUs = UInt32(min(20_000, (nextDeadline - now) / 1_000))
                    if sleepUs > 0 { usleep(sleepUs) }
                } else {
                    nextDeadline = now
                }

                if self.sinkLease.tryEnter() {
                    if let s = self.activeSink {
                        s(UnsafePointer(pcm), frames, fmt, mach_absolute_time())
                    }
                    self.sinkLease.exit()
                }
            }
        }
        thread.name = "SyntheticCaptureTone"
        thread.qualityOfService = .userInteractive
        lock.withLockUnchecked { $0.runningThread = thread }
        thread.start()
    }

    func stopSyntheticToneThread() {
        let (done, cb) = lock.withLock { state -> (DispatchSemaphore?, (@Sendable (StreamEvent) -> Void)?) in
            state.stopRequested = true
            let d = state.doneSemaphore
            state.doneSemaphore = nil
            state.runningThread = nil
            return (d, state.onStreamEvent)
        }
        cb?(.willStop)
        done?.wait()
    }
}

final class CountingLoopbackOutput: LoopbackOutput, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let pullLease = RTQuiescableLease()
    private var activePull: PlayoutPull?

    private let renderLoopIterationsCounter = RTAtomicInt64(0)
    private let pullCallbacksCounter = RTAtomicInt64(0)
    private let pulledFramesCounter = RTAtomicInt64(0)
    private let nonSilentCallbacksCounter = RTAtomicInt64(0)
    private let peakAbsSampleCounter = RTAtomicInt32(0)
    private let firstNonSilentUptimeNsCounter = RTAtomicInt64(0)

    private struct State: @unchecked Sendable {
        var timing: StreamTiming = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 2), buffer: 0.01, latency: 0.01)
        var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
        var onState: (@Sendable (UInt64, OutputState) -> Void)?
        var running: Bool = false
        var stopRequested: Bool = false
        var doneSemaphore: DispatchSemaphore?
        var frameSizeSequence: [Int] = [480]
    }

    var levelDBFS: Float { -20.0 }
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
        get { lock.withLock { $0.onStreamEvent } }
        set { lock.withLock { $0.onStreamEvent = newValue } }
    }
    var onState: (@Sendable (UInt64, OutputState) -> Void)? {
        get { lock.withLock { $0.onState } }
        set { lock.withLock { $0.onState = newValue } }
    }

    var renderLoopIterations: Int64 { renderLoopIterationsCounter.load() }
    var pullCallbacks: Int64 { pullCallbacksCounter.load() }
    var pulledFrames: Int64 { pulledFramesCounter.load() }
    var nonSilentCallbacks: Int64 { nonSilentCallbacksCounter.load() }
    var peakAbsSample: Int32 { peakAbsSampleCounter.load() }
    var firstNonSilentUptimeNs: UInt64 { UInt64(bitPattern: firstNonSilentUptimeNsCounter.load()) }

    func resetCounters() {
        renderLoopIterationsCounter.store(0)
        pullCallbacksCounter.store(0)
        pulledFramesCounter.store(0)
        nonSilentCallbacksCounter.store(0)
        peakAbsSampleCounter.store(0)
        firstNonSilentUptimeNsCounter.store(0)
    }

    func setFrameSizeSequence(_ sizes: [Int]) {
        lock.withLock { $0.frameSizeSequence = sizes.isEmpty ? [480] : sizes }
    }

    func replacePull(_ pull: PlayoutPull?) {
        pullLease.deactivateAndQuiesce()
        activePull = pull
        if pull != nil {
            pullLease.activate()
        }
    }

    func setRunning(_ running: Bool, token: UInt64) {
        if running {
            startOutput(token: token)
        } else {
            stopOutput(token: token)
        }
    }

    func startOutput(timing: StreamTiming? = nil, token: UInt64 = 1) {
        stopOutput(token: token)
        let effectiveTiming: StreamTiming
        if let timing {
            lock.withLock { $0.timing = timing }
            effectiveTiming = timing
        } else {
            effectiveTiming = lock.withLock { $0.timing }
        }

        let (streamEvent, stateEvent) = lock.withLock { ($0.onStreamEvent, $0.onState) }
        streamEvent?(.willStart(effectiveTiming, onDevice: true))

        let done = DispatchSemaphore(value: 0)
        lock.withLock {
            $0.running = true
            $0.stopRequested = false
            $0.doneSemaphore = done
        }
        stateEvent?(token, .running)

        let thread = Thread { [self] in
            defer { done.signal() }
            let fmt = effectiveTiming.format
            let maxFrames = 1024
            let buf = UnsafeMutablePointer<Int16>.allocate(capacity: maxFrames * max(1, fmt.channels))
            defer { buf.deallocate() }

            var idx = 0
            var nextDeadline = DispatchTime.now().uptimeNanoseconds
            while !self.lock.withLock({ $0.stopRequested }) {
                let sizes = self.lock.withLock { $0.frameSizeSequence }
                let frames = min(maxFrames, max(16, sizes[idx % sizes.count]))
                idx &+= 1
                let count = frames * fmt.channels
                memset(buf, 0, count * MemoryLayout<Int16>.size)

                let periodNs = UInt64(Double(frames) / fmt.sampleRate * 1_000_000_000.0)
                nextDeadline &+= periodNs
                let now = DispatchTime.now().uptimeNanoseconds
                if nextDeadline > now {
                    let sleepUs = UInt32(min(20_000, (nextDeadline - now) / 1_000))
                    if sleepUs > 0 { usleep(sleepUs) }
                } else {
                    nextDeadline = now
                }

                self.renderLoopIterationsCounter.addAndFetch(1)
                if self.pullLease.tryEnter() {
                    if let pull = self.activePull {
                        pull(buf, frames, fmt)
                        self.pullCallbacksCounter.addAndFetch(1)
                        self.pulledFramesCounter.addAndFetch(Int64(frames))
                        var localPeak: Int32 = 0
                        var sIdx = 0
                        while sIdx < count {
                            let v = abs(Int32(buf[sIdx]))
                            if v > localPeak { localPeak = v }
                            sIdx &+= 1
                        }
                        if localPeak > 0 {
                            let nowNs = Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)
                            _ = self.firstNonSilentUptimeNsCounter.compareExchange(expected: 0, desired: nowNs)
                            self.nonSilentCallbacksCounter.addAndFetch(1)
                            let cur = self.peakAbsSampleCounter.load()
                            if localPeak > cur {
                                self.peakAbsSampleCounter.store(localPeak)
                            }
                        }
                    }
                    self.pullLease.exit()
                }
            }
        }
        thread.name = "CountingLoopbackOutput"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stopOutput(token: UInt64 = 1) {
        let (done, streamEvent, stateEvent) = lock.withLock { state -> (DispatchSemaphore?, (@Sendable (StreamEvent) -> Void)?, (@Sendable (UInt64, OutputState) -> Void)?) in
            guard state.running else { return (nil, nil, nil) }
            state.stopRequested = true
            state.running = false
            let d = state.doneSemaphore
            state.doneSemaphore = nil
            return (d, state.onStreamEvent, state.onState)
        }
        streamEvent?(.willStop)
        done?.wait()
        stateEvent?(token, .stopped)
    }
}

/// Fake `LKRTCAudioDeviceDelegate` executing `dispatchSync` on a dedicated ADM queue
/// (reentrant-safe) and tracking exact notification order + real-time delivery counts.
final class FakeADMDelegate: NSObject, LKRTCAudioDeviceDelegate, @unchecked Sendable {
    let admQueue = DispatchQueue(label: "FakeADM.thread")
    private let admQueueKey = DispatchSpecificKey<UInt8>()
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let playoutFillAtomic = RTAtomicInt32(1234)

    private struct State {
        var events: [String] = []
        var observedInputRates: [Double] = []
        var observedOutputRates: [Double] = []
        var playoutFillValue: Int16 = 1234
        var deliverCallbackThreads: Set<UInt64> = []
        var playoutCallbackThreads: Set<UInt64> = []
    }

    let deliveredCallbacks = RTAtomicInt64(0)
    let deliveredFrames = RTAtomicInt64(0)
    let playoutCallbacks = RTAtomicInt64(0)
    let playoutFrames = RTAtomicInt64(0)
    weak var device: (any LKRTCAudioDevice)?
    var recordEventsOnAudioThread: Bool = false
    /// Optional hook invoked inside `getPlayoutData` AFTER filling the buffer with non-zero samples.
    var onPlayoutPullFilled: (@Sendable () -> Void)?
    /// Optional hook invoked inside `deliverRecordedData` when an admitted capture delivery executes.
    var onRecordedDataEntered: (@Sendable () -> Void)?

    override init() {
        super.init()
        admQueue.setSpecific(key: admQueueKey, value: 1)
    }

    var events: [String] { lock.withLock { $0.events } }
    var observedInputRates: [Double] { lock.withLock { $0.observedInputRates } }
    var observedOutputRates: [Double] { lock.withLock { $0.observedOutputRates } }

    var playoutFillSample: Int16 {
        get { Int16(truncatingIfNeeded: playoutFillAtomic.load()) }
        set { playoutFillAtomic.store(Int32(newValue)) }
    }

    func setPlayoutFillValue(_ value: Int16) {
        playoutFillAtomic.store(Int32(value))
        lock.withLock { $0.playoutFillValue = value }
    }

    var deliverRecordedData: LKRTCAudioDeviceDeliverRecordedDataBlock {
        if !recordEventsOnAudioThread {
            let cbCounter = deliveredCallbacks
            let frCounter = deliveredFrames
            let hook = onRecordedDataEntered
            return { _, _, _, frameCount, _, _, _ in
                hook?()
                cbCounter.addAndFetch(1)
                frCounter.addAndFetch(Int64(frameCount))
                return noErr
            }
        }
        let hook = onRecordedDataEntered
        return { [weak self] _, _, _, frameCount, _, _, _ in
            hook?()
            guard let self else { return noErr }
            self.deliveredCallbacks.addAndFetch(1)
            self.deliveredFrames.addAndFetch(Int64(frameCount))
            self.lock.withLock { $0.events.append("deliver:\(frameCount)") }
            return noErr
        }
    }

    var getPlayoutData: LKRTCAudioDeviceGetPlayoutDataBlock {
        let cbCounter = playoutCallbacks
        let frCounter = playoutFrames
        let fillAtomic = playoutFillAtomic
        let hook = onPlayoutPullFilled
        return { _, _, _, frameCount, outputData in
            cbCounter.addAndFetch(1)
            frCounter.addAndFetch(Int64(frameCount))
            let fill = Int16(truncatingIfNeeded: fillAtomic.load())
            if let base = outputData.pointee.mBuffers.mData {
                let sampleCount = Int(outputData.pointee.mBuffers.mDataByteSize) / MemoryLayout<Int16>.size
                let ptr = base.assumingMemoryBound(to: Int16.self)
                var i = 0
                while i < sampleCount {
                    ptr[i] = fill
                    i &+= 1
                }
            }
            hook?()
            return noErr
        }
    }

    var preferredInputSampleRate: Double { 48_000 }
    var preferredInputIOBufferDuration: TimeInterval { 0.01 }
    var preferredOutputSampleRate: Double { 48_000 }
    var preferredOutputIOBufferDuration: TimeInterval { 0.01 }

    func notifyAudioInputParametersChange() {
        let rate = device?.deviceInputSampleRate ?? 0
        lock.withLock {
            $0.events.append("inputParamsChanged:\(Int(rate))")
            $0.observedInputRates.append(rate)
        }
    }

    func notifyAudioOutputParametersChange() {
        let rate = device?.deviceOutputSampleRate ?? 0
        lock.withLock {
            $0.events.append("outputParamsChanged:\(Int(rate))")
            $0.observedOutputRates.append(rate)
        }
    }

    func notifyAudioInputInterrupted() {
        lock.withLock { $0.events.append("inputInterrupted") }
    }

    func notifyAudioOutputInterrupted() {
        lock.withLock { $0.events.append("outputInterrupted") }
    }

    func dispatchAsync(_ block: @escaping () -> Void) {
        let box = RTUncheckedSendable(block)
        admQueue.async { box.value() }
    }

    func dispatchSync(_ block: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: admQueueKey) != nil {
            block()
        } else {
            admQueue.sync(execute: block)
        }
    }
}

// MARK: - Adapter Tests

final class AdaptersTests: XCTestCase {
    func testCaptureFanOutTwoGatedConsumersAndNeverTouchesCaptureUnit() {
        let stream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: stream, assumeStreamInitiallyActive: true)

        guard let a = fanOut.makeAdapter(), let b = fanOut.makeAdapter() else {
            XCTFail("Expected 2 preallocated consumer slots")
            return
        }
        // Third adapter must be refused (max 2 preallocated slots).
        XCTAssertNil(fanOut.makeAdapter())

        let delA = FakeADMDelegate(); delA.device = a
        let delB = FakeADMDelegate(); delB.device = b
        XCTAssertTrue(a.initialize(with: delA))
        XCTAssertTrue(a.initializeRecording())
        XCTAssertTrue(a.startRecording())

        XCTAssertTrue(b.initialize(with: delB))
        XCTAssertTrue(b.initializeRecording())
        XCTAssertTrue(b.startRecording())

        // WebRTC startRecording must NEVER start or stop the capture unit!
        XCTAssertEqual(stream.startCallCount, 0)
        XCTAssertEqual(stream.stopCallCount, 0)

        // Both start gated CLOSED.
        XCTAssertFalse(a.isGateOpen)
        XCTAssertFalse(b.isGateOpen)

        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 500, count: 480)
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<10 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(delA.deliveredCallbacks.load(), 0)
        XCTAssertEqual(delB.deliveredCallbacks.load(), 0)

        // Open gate on A only.
        a.setGate(true)
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<5 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(delA.deliveredCallbacks.load(), 5)
        XCTAssertEqual(delB.deliveredCallbacks.load(), 0)

        // Open gate on B too: both receive identical frames.
        b.setGate(true)
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<7 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(delA.deliveredCallbacks.load(), 12)
        XCTAssertEqual(delB.deliveredCallbacks.load(), 7)

        // Close gate on A: B keeps receiving, A stops immediately.
        a.setGate(false)
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<4 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(delA.deliveredCallbacks.load(), 12)
        XCTAssertEqual(delB.deliveredCallbacks.load(), 11)

        // Stop & terminate never touch capture unit.
        XCTAssertTrue(a.stopRecording())
        XCTAssertTrue(a.terminateDevice())
        XCTAssertTrue(b.stopRecording())
        XCTAssertTrue(b.terminateDevice())
        XCTAssertEqual(stream.startCallCount, 0)
        XCTAssertEqual(stream.stopCallCount, 0)
    }

    func testCaptureStreamEventNotifiesInterruptedThenParamsBeforeDelivery() {
        let stream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: stream, assumeStreamInitiallyActive: false)
        guard let adapter = fanOut.makeAdapter() else {
            XCTFail("Failed to allocate adapter")
            return
        }
        let del = FakeADMDelegate()
        del.device = adapter
        del.recordEventsOnAudioThread = true

        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializeRecording())
        XCTAssertTrue(adapter.startRecording())
        adapter.setGate(true)

        // Deliver while stream inactive -> dropped.
        let fmt44 = PCMFormat(sampleRate: 44_100, channels: 1)
        let samples = [Int16](repeating: 100, count: 256)
        samples.withUnsafeBufferPointer { buf in
            fanOut.deliver(samples: buf.baseAddress!, frames: 256, format: fmt44, hostTime: mach_absolute_time())
        }
        XCTAssertEqual(del.deliveredCallbacks.load(), 0)

        // Simulate unit start with 44.1 kHz, 256 frames (~5.8 ms), 8 ms latency.
        let newTiming = StreamTiming(fmt44, buffer: 256.0 / 44_100.0, latency: 0.008)
        fanOut.handleStreamEvent(.willStart(newTiming, onDevice: true))

        XCTAssertEqual(adapter.deviceInputSampleRate, 44_100)
        XCTAssertEqual(adapter.inputNumberOfChannels, 1)
        XCTAssertEqual(adapter.inputIOBufferDuration, 256.0 / 44_100.0, accuracy: 1e-6)
        XCTAssertEqual(adapter.inputLatency, 0.008, accuracy: 1e-6)

        // Now deliver on the new format.
        samples.withUnsafeBufferPointer { buf in
            fanOut.deliver(samples: buf.baseAddress!, frames: 256, format: fmt44, hostTime: mach_absolute_time())
        }

        let events = del.events
        guard let lastInterrupted = events.lastIndex(of: "inputInterrupted"),
              let lastParams = events.lastIndex(of: "inputParamsChanged:44100"),
              let firstDeliver = events.firstIndex(of: "deliver:256") else {
            XCTFail("Expected ordered notifications before delivery, got: \(events)")
            return
        }
        XCTAssertLessThan(lastInterrupted, lastParams)
        XCTAssertLessThan(lastParams, firstDeliver)

        // willStop immediately suppresses further delivery.
        fanOut.handleStreamEvent(.willStop)
        samples.withUnsafeBufferPointer { buf in
            fanOut.deliver(samples: buf.baseAddress!, frames: 256, format: fmt44, hostTime: mach_absolute_time())
        }
        XCTAssertEqual(del.deliveredCallbacks.load(), 1)
        adapter.detach()
    }

    func testPlayoutRouterDrainTimerDeviceHandoffAndRouteSwitch() {
        let output = CountingLoopbackOutput()
        let router = PlayoutRouter(output: output)

        let a = router.makeAdapter()
        let b = router.makeAdapter()
        let delA = FakeADMDelegate(); delA.device = a
        let delB = FakeADMDelegate(); delB.device = b

        // Receive-only contract
        XCTAssertFalse(a.initializeRecording())
        XCTAssertFalse(a.startRecording())

        XCTAssertTrue(a.initialize(with: delA))
        XCTAssertTrue(a.initializePlayout())
        XCTAssertTrue(a.startPlayout())

        XCTAssertTrue(b.initialize(with: delB))
        XCTAssertTrue(b.initializePlayout())
        XCTAssertTrue(b.startPlayout())

        // While output is stopped, BOTH A and B advance via their own 10 ms drain timers!
        XCTAssertTrue(
            waitUntil(timeout: 10.0) { a.drainTickCount > 2 && b.drainTickCount > 2 },
            "Both A and B must advance via their drain timers while output is stopped (a=\(a.drainTickCount), b=\(b.drainTickCount))"
        )
        XCTAssertTrue(a.isDrainRunning)
        XCTAssertTrue(b.isDrainRunning)
        XCTAssertGreaterThan(a.drainTickCount, 2)
        XCTAssertGreaterThan(b.drainTickCount, 2)

        // Route A and start output device -> A moves from drainTimer to device, B stays draining!
        router.route(to: a)
        output.startOutput(token: 1)
        let bDrainsAtDeviceStart = b.drainTickCount
        XCTAssertTrue(
            waitUntil(timeout: 10.0) {
                output.pullCallbacks > 2 && output.nonSilentCallbacks > 2 && b.drainTickCount > bDrainsAtDeviceStart + 2
            },
            "Output must pull non-silent audio from A while B continues draining (pulls=\(output.pullCallbacks), nonSilent=\(output.nonSilentCallbacks), bDrains=\(b.drainTickCount))"
        )

        XCTAssertFalse(a.isDrainRunning)
        XCTAssertTrue(b.isDrainRunning)
        XCTAssertGreaterThan(output.pullCallbacks, 2)
        XCTAssertGreaterThan(output.nonSilentCallbacks, 2)

        // Verify A received interrupted -> paramsChanged on handoff.
        XCTAssertGreaterThanOrEqual(a.notificationCounts.interrupted, 2)
        XCTAssertEqual(a.notificationCounts.interrupted, a.notificationCounts.parametersChanged)

        // Route switch A -> B while device runs!
        router.route(to: b)
        router.waitForReconcileForTesting()
        let bDrainsAfterSwitch = b.drainTickCount
        let aDrainsAfterSwitch = a.drainTickCount
        let nonSilentAfterSwitch = output.nonSilentCallbacks
        XCTAssertTrue(
            waitUntil(timeout: 10.0) {
                a.drainTickCount > aDrainsAfterSwitch + 2 && output.nonSilentCallbacks > nonSilentAfterSwitch + 2
            },
            "After A->B switch, A must return to drain timer while B drives device output"
        )

        XCTAssertTrue(a.isDrainRunning)
        XCTAssertFalse(b.isDrainRunning)
        // B stopped draining on its timer and moved to device pull.
        XCTAssertEqual(b.drainTickCount, bDrainsAfterSwitch)

        // Stop output -> B automatically returns to drain timer!
        output.stopOutput(token: 1)
        XCTAssertTrue(
            waitUntil(timeout: 10.0) { b.drainTickCount > bDrainsAfterSwitch + 2 },
            "Stopping output must return B to its drain timer (before=\(bDrainsAfterSwitch), after=\(b.drainTickCount))"
        )
        XCTAssertTrue(b.isDrainRunning)
        XCTAssertGreaterThan(b.drainTickCount, bDrainsAfterSwitch)

        // Silence route while device runs -> output pulls zeros (nil pull).
        output.startOutput(token: 2)
        router.route(to: nil)
        router.waitForReconcileForTesting()
        output.resetCounters()
        let bDrainsAtSilence = b.drainTickCount
        XCTAssertTrue(
            waitUntil(timeout: 10.0) { output.renderLoopIterations > 2 && b.drainTickCount > bDrainsAtSilence + 2 },
            "Silenced output must keep rendering silence while B stays on drain timer"
        )
        XCTAssertEqual(output.pullCallbacks, 0)
        XCTAssertEqual(output.nonSilentCallbacks, 0)
        XCTAssertTrue(b.isDrainRunning)

        output.stopOutput(token: 2)
        a.detach(); b.detach()
        router.waitForReclaimForTesting()
        XCTAssertTrue(a.stopPlayout()); XCTAssertTrue(a.terminateDevice())
        XCTAssertTrue(b.stopPlayout()); XCTAssertTrue(b.terminateDevice())
    }

    func testVaryingFrameSizes128To512AndZeroRealTimeAllocations() {
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)

        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0),
            initiallyActive: true
        )
        let capA = fanOut.makeAdapter()!
        let capB = fanOut.makeAdapter()!
        let delCapA = FakeADMDelegate(); delCapA.device = capA
        let delCapB = FakeADMDelegate(); delCapB.device = capB
        XCTAssertTrue(capA.initialize(with: delCapA))
        XCTAssertTrue(capA.initializeRecording())
        XCTAssertTrue(capA.startRecording())
        XCTAssertTrue(capB.initialize(with: delCapB))
        XCTAssertTrue(capB.initializeRecording())
        XCTAssertTrue(capB.startRecording())
        capA.setGate(true)
        capB.setGate(true)

        let playAdapter = PlayoutDeviceAdapter()
        let delPlay = FakeADMDelegate(); delPlay.device = playAdapter
        XCTAssertTrue(playAdapter.initialize(with: delPlay))
        XCTAssertTrue(playAdapter.initializePlayout())
        XCTAssertTrue(playAdapter.startPlayout())
        // Move to device mode so drain timer isn't running concurrently with direct test calls.
        XCTAssertTrue(playAdapter.prepareForDeviceCallbacks(timing: StreamTiming(fmtOut, buffer: 0.01, latency: 0)))
        let initialPlayFrames = delPlay.playoutFrames.load()

        let frameSizes = [128, 192, 256, 320, 384, 480, 512]
        let inBuf = UnsafeMutablePointer<Int16>.allocate(capacity: 512)
        let outBuf = UnsafeMutablePointer<Int16>.allocate(capacity: 512 * 2)
        inBuf.initialize(repeating: 777, count: 512)
        outBuf.initialize(repeating: 0, count: 512 * 2)
        defer {
            inBuf.deallocate()
            outBuf.deallocate()
        }

        // Warm up once before measuring allocations.
        fanOut.deliver(samples: UnsafePointer(inBuf), frames: 480, format: fmtIn, hostTime: mach_absolute_time())
        playAdapter.pullOnAudioThread(buffer: outBuf, frames: 480, format: fmtOut)

        let iterations = 2_000
        var captureDeadlines = CallbackDeadlineTracker(sampleRate: fmtIn.sampleRate)
        var playoutDeadlines = CallbackDeadlineTracker(sampleRate: fmtOut.sampleRate)
        var expectedFrames: Int64 = 480

        let captureAllocs = countHeapAllocationsOnCurrentThread {
            var i = 0
            while i < iterations {
                let n = frameSizes[i % frameSizes.count]
                let t0 = DispatchTime.now().uptimeNanoseconds
                fanOut.deliver(samples: UnsafePointer(inBuf), frames: n, format: fmtIn, hostTime: t0)
                let dtUs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000.0
                captureDeadlines.record(durationUs: dtUs, frames: n)
                expectedFrames &+= Int64(n)
                i &+= 1
            }
        }

        let playoutAllocs = countHeapAllocationsOnCurrentThread {
            var i = 0
            while i < iterations {
                let n = frameSizes[i % frameSizes.count]
                let t0 = DispatchTime.now().uptimeNanoseconds
                playAdapter.pullOnAudioThread(buffer: outBuf, frames: n, format: fmtOut)
                let dtUs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000.0
                playoutDeadlines.record(durationUs: dtUs, frames: n)
                i &+= 1
            }
        }

        XCTAssertEqual(captureAllocs, 0, "CaptureFanOut real-time path must perform ZERO heap allocations")
        XCTAssertEqual(playoutAllocs, 0, "PlayoutDeviceAdapter real-time path must perform ZERO heap allocations")
        // Real product limit: 0 frame-deadline overruns on an unloaded host; allow bounded OS scheduler preemption jitter under CI=true while still reporting the measurement.
        let maxAllowedOverruns = isCIEnvironment ? 20 : 0
        XCTAssertLessThanOrEqual(
            captureDeadlines.overrunCount,
            maxAllowedOverruns,
            String(
                format: "Capture callback overran frame duration deadline (%d overruns > limit %d; worst %.1f us / %.1f us for %d frames @ %.0f Hz)",
                captureDeadlines.overrunCount,
                maxAllowedOverruns,
                captureDeadlines.worstDurationUs,
                captureDeadlines.worstDeadlineUs,
                captureDeadlines.worstFrames,
                fmtIn.sampleRate
            )
        )
        XCTAssertLessThanOrEqual(
            playoutDeadlines.overrunCount,
            maxAllowedOverruns,
            String(
                format: "Playout callback overran frame duration deadline (%d overruns > limit %d; worst %.1f us / %.1f us for %d frames @ %.0f Hz)",
                playoutDeadlines.overrunCount,
                maxAllowedOverruns,
                playoutDeadlines.worstDurationUs,
                playoutDeadlines.worstDeadlineUs,
                playoutDeadlines.worstFrames,
                fmtOut.sampleRate
            )
        )
        XCTAssertEqual(delCapA.deliveredFrames.load(), expectedFrames)
        XCTAssertEqual(delCapB.deliveredFrames.load(), expectedFrames)
        XCTAssertEqual(delPlay.playoutFrames.load() - initialPlayFrames, expectedFrames)
        XCTAssertEqual(outBuf[0], 1234)
        print(String(
            format: "ADAPTER_RT_PROOF allocs=(capture:%lld,playout:%lld) frames=%lld maxCallbackUs=(capture:%.1f,playout:%.1f) overruns=(capture:%d,playout:%d) worstRatio=(capture:%.4f,playout:%.4f)",
            captureAllocs,
            playoutAllocs,
            expectedFrames,
            captureDeadlines.maxDurationUs,
            playoutDeadlines.maxDurationUs,
            captureDeadlines.overrunCount,
            playoutDeadlines.overrunCount,
            captureDeadlines.worstRatio,
            playoutDeadlines.worstRatio
        ))

        capA.detach(); capB.detach()
        playAdapter.detach()
        _ = capA.terminateDevice(); _ = capB.terminateDevice()
        _ = playAdapter.terminateDevice()
    }

    func testAdapterTeardown200TimesUnderConcurrentLoad() {
        let stream = SyntheticCaptureStream()
        stream.setFrameSizeSequence([128, 256, 480, 512])
        let fanOut = CaptureFanOut(stream: stream, assumeStreamInitiallyActive: true)
        stream.startSyntheticToneThread()

        let output = CountingLoopbackOutput()
        output.setFrameSizeSequence([128, 256, 480, 512])
        let router = PlayoutRouter(output: output)
        output.startOutput(token: 1)

        defer {
            stream.stopSyntheticToneThread()
            output.stopOutput(token: 1)
        }

        for i in 0..<200 {
            guard let cap = fanOut.makeAdapter() else {
                XCTFail("Slot leaked at iteration \(i)")
                return
            }
            let delCap = FakeADMDelegate(); delCap.device = cap
            XCTAssertTrue(cap.initialize(with: delCap))
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())
            cap.setGate(true)

            let play = router.makeAdapter()
            let delPlay = FakeADMDelegate(); delPlay.device = play
            XCTAssertTrue(play.initialize(with: delPlay))
            XCTAssertTrue(play.initializePlayout())
            XCTAssertTrue(play.startPlayout())
            router.route(to: play)

            // Briefly let real-time threads fire, and occasionally inject stream events mid-cycle.
            usleep(1_000)
            if i % 25 == 0 {
                fanOut.handleStreamEvent(.willStop)
                fanOut.handleStreamEvent(.willStart(stream.timing, onDevice: true))
            }

            // Tear down while both capture and playout threads are actively firing!
            cap.detach()
            XCTAssertTrue(cap.stopRecording())
            XCTAssertTrue(cap.terminateDevice())

            play.detach()
            XCTAssertTrue(play.stopPlayout())
            XCTAssertTrue(play.terminateDevice())
        }

        XCTAssertEqual(fanOut.attachedConsumerCount, 0)
        XCTAssertNil(router.routedAdapter)
    }

    // MARK: - Retiring adapter cannot clear its replacement's callback

    func testRetiringAdapterTerminateThenDetachOrDeinitCannotClearReplacementCallback() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0),
            initiallyActive: true
        )
        let samples = [Int16](repeating: 420, count: 480)

        var retiring: CaptureDeviceAdapter? = fanOut.makeAdapter()
        guard let adapterA = retiring else {
            XCTFail("Expected slot 0")
            return
        }
        // Occupy slot 1 so replacement MUST reuse slot 0!
        guard let filler = fanOut.makeAdapter() else {
            XCTFail("Expected slot 1")
            return
        }
        defer { filler.detach() }

        let delA = FakeADMDelegate(); delA.device = adapterA
        XCTAssertTrue(adapterA.initialize(with: delA))
        XCTAssertTrue(adapterA.initializeRecording())
        XCTAssertTrue(adapterA.startRecording())
        adapterA.setGate(true)

        // Terminate adapterA (releases slot 0), while keeping adapterA alive so it later calls stopRecording/detach/deinit!
        XCTAssertTrue(adapterA.terminateDevice())

        // Replacement adapterB immediately claims slot 0!
        guard let adapterB = fanOut.makeAdapter() else {
            XCTFail("Expected replacement to claim freed slot 0")
            return
        }
        let delB = FakeADMDelegate(); delB.device = adapterB
        XCTAssertTrue(adapterB.initialize(with: delB))
        XCTAssertTrue(adapterB.initializeRecording())
        XCTAssertTrue(adapterB.startRecording())
        adapterB.setGate(true)

        // Now retiring adapterA runs late teardown methods AND deallocates!
        _ = adapterA.stopRecording()
        adapterA.setGate(false)
        adapterA.detach()
        retiring = nil

        // Deliver audio: replacement adapterB MUST still have its callback intact and receive every frame!
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<5 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(delB.deliveredCallbacks.load(), 5, "Retiring adapter must never clear or disable its replacement's callback")
        XCTAssertEqual(delA.deliveredCallbacks.load(), 0)

        adapterB.detach()
        _ = adapterB.terminateDevice()
    }

    func testSlotOwnershipGenerationRejectsStaleMutations() {
        let slot = CaptureFanOutSlot()
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)

        let gate1 = CaptureAudioGate()
        let gen1 = slot.claimOwnership()
        let del1 = FakeADMDelegate()
        XCTAssertTrue(slot.configureIfQuiescent(ownerGeneration: gen1, deliverBlock: del1.deliverRecordedData, gateWordPointer: gate1.atomicWordPointer, format: fmt))
        XCTAssertTrue(slot.clearAlreadyDrained(ownerGeneration: gen1))

        let gate2 = CaptureAudioGate(externalGateEnabled: true)
        let gen2 = slot.claimOwnership()
        XCTAssertNotEqual(gen1, gen2)
        let del2 = FakeADMDelegate()
        XCTAssertTrue(slot.configureIfQuiescent(ownerGeneration: gen2, deliverBlock: del2.deliverRecordedData, gateWordPointer: gate2.atomicWordPointer, format: fmt))
        XCTAssertTrue(slot.activateLease(ownerGeneration: gen2))
        // Open gate2's atomic bit directly for this low-level slot ownership test.
        let openGen = gate2.currentGeneration
        let rawOpen = Int64(bitPattern: (openGen << 1) | 1)
        gate2.atomicWordPointer.pointee = rawOpen

        // Stale gen1 operations MUST be rejected and leave gen2 active & intact!
        XCTAssertFalse(slot.clearAlreadyDrained(ownerGeneration: gen1))
        XCTAssertFalse(slot.configureIfQuiescent(ownerGeneration: gen1, deliverBlock: nil, gateWordPointer: nil, format: fmt))
        slot.deactivateLease(ownerGeneration: gen1)

        let samples = [Int16](repeating: 333, count: 480)
        samples.withUnsafeBufferPointer { buf in
            slot.tryDeliverOnAudioThread(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
        }
        XCTAssertEqual(del2.deliveredCallbacks.load(), 1, "Stale ownership generation must not clear or deactivate replacement owner")
        _ = slot.clearAlreadyDrained(ownerGeneration: gen2)
    }

    // MARK: - Gate closure cannot race with older gate activation

    func testConcurrentInvalidationPreventsInFlightActivationFromOpeningGate() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0),
            initiallyActive: true
        )
        guard let adapter = fanOut.makeAdapter() else {
            XCTFail("Expected adapter")
            return
        }
        defer { adapter.detach() }

        let del = FakeADMDelegate(); del.device = adapter
        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializeRecording())
        XCTAssertTrue(adapter.startRecording())

        // Inject a synchronous invalidation (simulating concurrent boundary loss / recording stop / close)
        // at the exact moment `setGate(true)` is about to commit the open CAS!
        let invalidatedOnce = RTAtomicInt32(0)
        let gate = adapter.gate
        gate.testingHookBeforeOpenCommit = { _ in
            if invalidatedOnce.compareExchange(expected: 0, desired: 1) {
                _ = gate.closeAndAdvanceGenerationSynchronously()
            }
        }

        // Attempt to open the gate — the concurrent invalidation MUST prevent commit!
        adapter.setGate(true)
        gate.testingHookBeforeOpenCommit = nil

        XCTAssertFalse(adapter.isGateOpen, "Concurrent invalidation must abort the older open commit")
        XCTAssertFalse(gate.isOpenForAudioThread)

        let samples = [Int16](repeating: 600, count: 480)
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<5 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(del.deliveredCallbacks.load(), 0, "Zero audio frames may pass after invalidation aborts open")
    }

    func testGateClosureVsStartRecordingAndStreamRestartRaceNeverReopensClosedGate() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let timing = StreamTiming(fmt, buffer: 0.01, latency: 0)
        let fanOut = CaptureFanOut(initialTiming: timing, initiallyActive: true)
        guard let adapter = fanOut.makeAdapter() else {
            XCTFail("Expected adapter")
            return
        }
        defer { adapter.detach() }

        let del = FakeADMDelegate(); del.device = adapter
        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializeRecording())

        let samples = [Int16](repeating: 555, count: 480)

        // Repeatedly race setGate(true)/startRecording()/willStart against stopRecording()/setGate(false)/willStop
        // while verifying that once recording stops or gate closes, zero callbacks deliver until reopened!
        let stopQueue = DispatchQueue(label: "test.gateRace.stop", attributes: .concurrent)
        for _ in 0..<500 {
            XCTAssertTrue(adapter.startRecording())
            let group = DispatchGroup()
            group.enter()
            stopQueue.async {
                adapter.setGate(true)
                group.leave()
            }
            group.enter()
            stopQueue.async {
                _ = adapter.stopRecording()
                group.leave()
            }
            group.wait()

            // After both complete, recording is false -> gate MUST be closed and deliver 0 frames!
            XCTAssertFalse(adapter.isRecording)
            XCTAssertFalse(adapter.isGateOpen)
            let before = del.deliveredCallbacks.load()
            samples.withUnsafeBufferPointer { buf in
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
            XCTAssertEqual(del.deliveredCallbacks.load(), before, "Stopped recording must never deliver audio even after concurrent setGate(true)")
            adapter.setGate(false)
        }
    }

    // MARK: - Concurrent PlayoutDrainRunner stopAndWait / restart never deadlocks or overlaps

    func testPlayoutDrainRunnerConcurrentStopAndWaitReleasesAllWaitersWithoutDeadlock() {
        let inPull = DispatchSemaphore(value: 0)
        let releasePull = DispatchSemaphore(value: 0)
        let pullGate = RTAtomicInt32(0)

        let runner = PlayoutDrainRunner { _, _, _ in
            if pullGate.compareExchange(expected: 0, desired: 1) {
                inPull.signal()
                _ = releasePull.wait(timeout: .now() + .seconds(10))
            }
        }

        let stopQueue = DispatchQueue(label: "test.drain.concurrentStop", attributes: .concurrent)
        for _ in 0..<10 {
            pullGate.store(0)
            runner.start()
            // Wait until the drain thread is actively inside `pull` so all 4 callers definitely hit stopAndWait while running!
            XCTAssertEqual(inPull.wait(timeout: .now() + .seconds(10)), .success)

            let callers = 4
            let doneGroup = DispatchGroup()
            for _ in 0..<callers {
                doneGroup.enter()
                stopQueue.async {
                    runner.waitUntilStopped()
                    doneGroup.leave()
                }
            }

            // Give all 4 threads time to enter `stopAndWait()` before releasing the drain thread!
            usleep(10_000)
            releasePull.signal()

            let waitRes = doneGroup.wait(timeout: .now() + .seconds(10))
            XCTAssertEqual(waitRes, .success, "Concurrent stopAndWait() callers must all wake without deadlocking")
            XCTAssertFalse(runner.isRunning)
        }
    }

    func testPlayoutDrainRunnerRestartSerializesAgainstPreviousRunExitAndConcurrentAdapterTeardown() {
        let activePulls = RTAtomicInt32(0)
        let overlapDetected = RTAtomicInt32(0)

        let runner = PlayoutDrainRunner { _, _, _ in
            let current = activePulls.addAndFetch(1)
            if current > 1 {
                overlapDetected.store(1)
            }
            usleep(3_000)
            activePulls.addAndFetch(-1)
        }

        let q = DispatchQueue(label: "test.drain.restart", attributes: .concurrent)
        for _ in 0..<20 {
            let ticksBefore = runner.tickCount
            runner.start()
            XCTAssertTrue(waitUntil(timeout: 10.0) { runner.tickCount > ticksBefore })
            let g = DispatchGroup()
            g.enter()
            q.async {
                runner.waitUntilStopped()
                g.leave()
            }
            g.enter()
            q.async {
                usleep(1_000)
                runner.start()
                g.leave()
            }
            XCTAssertEqual(g.wait(timeout: .now() + .seconds(10)), .success)
            runner.waitUntilStopped()
        }
        XCTAssertEqual(overlapDetected.load(), 0, "Restart must wait for previous drain thread to exit completely")

        // Also stress concurrent router teardown (`detach`) vs WebRTC `stopPlayout` & `terminateDevice`.
        let output = CountingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        output.startOutput(token: 1)
        defer { output.stopOutput(token: 1) }

        for _ in 0..<30 {
            let adapter = router.makeAdapter()
            let del = FakeADMDelegate(); del.device = adapter
            XCTAssertTrue(adapter.initialize(with: del))
            XCTAssertTrue(adapter.initializePlayout())
            XCTAssertTrue(adapter.startPlayout())
            XCTAssertTrue(waitUntil(timeout: 10.0) { adapter.drainTickCount >= 1 }, "Ensure drain thread is live")

            let g = DispatchGroup()
            g.enter()
            q.async {
                adapter.detach()
                g.leave()
            }
            g.enter()
            q.async {
                _ = adapter.stopPlayout()
                g.leave()
            }
            g.enter()
            q.async {
                _ = adapter.terminateDevice()
                g.leave()
            }
            XCTAssertEqual(g.wait(timeout: .now() + .seconds(10)), .success, "Concurrent detach/stopPlayout/terminateDevice must never deadlock")
            XCTAssertFalse(adapter.isDrainRunning)
        }
    }

    // MARK: - Cumulative delivery counters persist across detach and terminate

    func testAdapterCumulativeDeliveryCountersPersistAcrossDetachAndTerminate() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0),
            initiallyActive: true
        )
        guard let adapter = fanOut.makeAdapter() else {
            XCTFail("Expected adapter")
            return
        }
        let del = FakeADMDelegate(); del.device = adapter
        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializeRecording())
        XCTAssertTrue(adapter.startRecording())
        adapter.setGate(true)

        let samples = [Int16](repeating: 250, count: 480)
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<5 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(adapter.deliveredCallbacks, 5)
        XCTAssertEqual(adapter.deliveredFrames, 2_400)

        // Tear down completely: persistent counters MUST retain earlier delivery counts (never reset to 0)!
        adapter.detach()
        XCTAssertTrue(adapter.terminateDevice())
        XCTAssertEqual(adapter.deliveredCallbacks, 5, "deliveredCallbacks must persist after detach/terminate")
        XCTAssertEqual(adapter.deliveredFrames, 2_400, "deliveredFrames must persist after detach/terminate")

        // A replacement adapter claiming the same slot MUST start cleanly at 0 (not inherit the old adapter's count)!
        guard let replacement = fanOut.makeAdapter() else {
            XCTFail("Expected replacement adapter")
            return
        }
        defer { replacement.detach() }
        XCTAssertEqual(replacement.deliveredCallbacks, 0)
        XCTAssertEqual(replacement.deliveredFrames, 0)
    }

    // MARK: - Callback deadline checker detects frame-duration overruns

    func testCallbackDeadlineTrackerDetectsFrameDurationOverruns() {
        var tracker48 = CallbackDeadlineTracker(sampleRate: 48_000)
        // 128 frames @ 48 kHz = 2666.67 us deadline.
        tracker48.record(durationUs: 2_500.0, frames: 128)
        XCTAssertEqual(tracker48.overrunCount, 0)
        tracker48.record(durationUs: 2_700.0, frames: 128)
        XCTAssertEqual(tracker48.overrunCount, 1)
        XCTAssertEqual(tracker48.worstFrames, 128)
        XCTAssertEqual(tracker48.worstDeadlineUs, (128.0 / 48_000.0) * 1_000_000.0, accuracy: 0.01)

        // 512 frames @ 48 kHz = 10666.67 us deadline.
        tracker48.record(durationUs: 10_000.0, frames: 512)
        XCTAssertEqual(tracker48.overrunCount, 1)
        tracker48.record(durationUs: 11_000.0, frames: 512)
        XCTAssertEqual(tracker48.overrunCount, 2)

        // 256 frames @ 44.1 kHz = 5804.99 us deadline.
        var tracker44 = CallbackDeadlineTracker(sampleRate: 44_100)
        tracker44.record(durationUs: 6_000.0, frames: 256)
        XCTAssertEqual(tracker44.overrunCount, 1)
    }

    // MARK: - Monotonic external gate intent on CaptureAudioGate

    func testStandaloneCaptureAudioGateStaleOpenAfterNewerCloseChangesNothing() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0),
            initiallyActive: true
        )
        guard let adapter = fanOut.makeAdapter() else {
            XCTFail("Expected adapter")
            return
        }
        defer { adapter.detach() }

        let del = FakeADMDelegate(); del.device = adapter
        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializeRecording())
        XCTAssertTrue(adapter.startRecording())

        // Require boundary verification directly on standalone CaptureAudioGate so we reproduce
        // the bug: stale setExternalGate(true) resuming after newer setExternalGate(false)
        // must NOT mutate externalGateEnabled = true or let the next verification reopen capture!
        let gate = adapter.gate
        gate.configureForLink(requireExplicitGate: true)

        let openEnteredHook = DispatchSemaphore(value: 0)
        let resumeStaleOpen = DispatchSemaphore(value: 0)
        let pausedFirstOpen = RTAtomicInt32(0)
        gate.testingHookBeforeApplyingExternalGate = { _, open in
            if open && pausedFirstOpen.compareExchange(expected: 0, desired: 1) {
                openEnteredHook.signal()
                resumeStaleOpen.wait()
            }
        }

        let doneGroup = DispatchGroup()
        doneGroup.enter()
        DispatchQueue.global().async {
            // Older setExternalGate(true) suspends BEFORE controlQueue!
            gate.setExternalGate(true)
            doneGroup.leave()
        }

        XCTAssertEqual(openEnteredHook.wait(timeout: .now() + .seconds(10)), .success)

        // Newer setExternalGate(false) runs completely while the older open is suspended!
        gate.setExternalGate(false)
        XCTAssertFalse(gate.isExternalGateEnabledForTesting)

        // Resume stale setExternalGate(true): MUST change NOTHING!
        resumeStaleOpen.signal()
        XCTAssertEqual(doneGroup.wait(timeout: .now() + .seconds(10)), .success)
        gate.testingHookBeforeApplyingExternalGate = nil

        XCTAssertFalse(gate.isExternalGateEnabledForTesting, "Stale setExternalGate(true) must NOT overwrite newer close intent")
        XCTAssertFalse(gate.isOpenForAudioThread)

        // Now next boundary verification succeeds -> capture MUST STAY CLOSED because external gate intent is false!
        let commit = gate.commitBoundaryVerified(evidenceGeneration: gate.currentGeneration)
        XCTAssertTrue(commit.committed)
        XCTAssertFalse(gate.isOpenForAudioThread, "Next verification must NOT reopen capture when external gate intent stayed false")

        let samples = [Int16](repeating: 700, count: 480)
        samples.withUnsafeBufferPointer { buf in
            for _ in 0..<5 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time())
            }
        }
        XCTAssertEqual(del.deliveredCallbacks.load(), 0, "Zero audio frames may pass against machine's closed external gate")

        // Also test BOTH races on standalone CaptureAudioGate:
        // (1) Close sets intent=false synchronously before controlQueue -> commitBoundaryVerified in that interval stays closed.
        // (2) Pending open (seq N) resuming BEFORE suspended close (seq N+1) reaches controlQueue is DEAD!
        gate.setExternalGate(true)
        XCTAssertTrue(gate.isOpenForAudioThread)

        let close4Suspended = DispatchSemaphore(value: 0)
        let releaseClose4 = DispatchSemaphore(value: 0)
        gate.testingHookBeforeApplyingExternalGate = { _, open in
            if !open {
                close4Suspended.signal()
                _ = releaseClose4.wait(timeout: .now() + .seconds(10))
            }
        }
        let gClose4 = DispatchGroup()
        gClose4.enter()
        DispatchQueue.global().async {
            gate.setExternalGate(false)
            gClose4.leave()
        }
        XCTAssertEqual(close4Suspended.wait(timeout: .now() + .seconds(10)), .success)
        XCTAssertFalse(gate.isExternalGateEnabledForTesting, "Standalone close must set intent=false synchronously")
        let commitMidClose = gate.commitBoundaryVerified(evidenceGeneration: gate.currentGeneration)
        XCTAssertTrue(commitMidClose.committed)
        XCTAssertFalse(gate.isOpenForAudioThread, "Fresh verification during suspended close must not reopen gate")
        releaseClose4.signal()
        XCTAssertEqual(gClose4.wait(timeout: .now() + .seconds(10)), .success)
        gate.testingHookBeforeApplyingExternalGate = nil

        let open5Suspended = DispatchSemaphore(value: 0)
        let releaseOpen5 = DispatchSemaphore(value: 0)
        let close6Suspended = DispatchSemaphore(value: 0)
        let releaseClose6 = DispatchSemaphore(value: 0)
        gate.testingHookBeforeApplyingExternalGate = { _, open in
            if open {
                open5Suspended.signal()
                _ = releaseOpen5.wait(timeout: .now() + .seconds(10))
            } else {
                close6Suspended.signal()
                _ = releaseClose6.wait(timeout: .now() + .seconds(10))
            }
        }
        let gOpen5 = DispatchGroup()
        let gClose6 = DispatchGroup()
        gOpen5.enter()
        DispatchQueue.global().async {
            gate.setExternalGate(true) // pending open
            gOpen5.leave()
        }
        XCTAssertEqual(open5Suspended.wait(timeout: .now() + .seconds(10)), .success)
        gClose6.enter()
        DispatchQueue.global().async {
            gate.setExternalGate(false) // close, also suspended before controlQueue
            gClose6.leave()
        }
        XCTAssertEqual(close6Suspended.wait(timeout: .now() + .seconds(10)), .success)

        // Resume pending open and wait for it to finish BEFORE close reaches controlQueue -> MUST BE DEAD!
        releaseOpen5.signal()
        XCTAssertEqual(gOpen5.wait(timeout: .now() + .seconds(10)), .success)
        _ = gate.commitBoundaryVerified(evidenceGeneration: gate.currentGeneration)
        XCTAssertFalse(gate.isExternalGateEnabledForTesting, "Pending open before close must be dead on standalone gate")
        XCTAssertFalse(gate.isOpenForAudioThread)
        releaseClose6.signal()
        XCTAssertEqual(gClose6.wait(timeout: .now() + .seconds(10)), .success)
        gate.testingHookBeforeApplyingExternalGate = nil
    }

    // MARK: - Receiver device-output callback reads authorization before & after pull

    func testPlayoutDeviceOutputZeroesWhenClosedRevokedMidPullOrABAChangedWhileDiscardTimerKeepsPulling() {
        let fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        let auth = LinkAudioAuthorization(
            externalGateEnabled: true,
            statsCacheLifetimeNs: 60_000_000,
            monotonicClockNs: { clockNs.withLock { $0 } }
        )

        let output = CountingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        let adapter = router.makeAdapter()
        adapter.bindLinkAuthorization(auth)

        let midPullAction = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let del = FakeADMDelegate()
        del.device = adapter
        del.onPlayoutPullFilled = {
            if let fn = midPullAction.withLock({ $0 }) {
                fn()
            }
        }

        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializePlayout())
        XCTAssertTrue(adapter.startPlayout())

        // 1. Discard timer keeps pulling continuously while authorization is CLOSED!
        XCTAssertFalse(auth.isOpen)
        XCTAssertTrue(
            waitUntil(timeout: 10.0) { adapter.drainTickCount > 2 && del.playoutCallbacks.load() > 2 },
            "Discard timer must keep pulling while authorization is closed (ticks=\(adapter.drainTickCount), callbacks=\(del.playoutCallbacks.load()))"
        )
        XCTAssertTrue(adapter.isDrainRunning)
        XCTAssertGreaterThan(adapter.drainTickCount, 2, "Discard timer must keep pulling while authorization is closed")
        XCTAssertGreaterThan(del.playoutCallbacks.load(), 2)

        // 2. Early route onto running LoopbackOutput while authorization is STILL CLOSED -> 100% ZEROES!
        router.route(to: adapter)
        output.startOutput(token: 1)
        output.resetCounters()
        XCTAssertTrue(
            waitUntil(timeout: 10.0) { output.pullCallbacks > 2 },
            "Device output should be pulling (got \(output.pullCallbacks))"
        )
        XCTAssertGreaterThan(output.pullCallbacks, 2, "Device output should be pulling")
        XCTAssertEqual(output.nonSilentCallbacks, 0, "Early route while unverified must emit ZERO non-zero samples")
        XCTAssertEqual(output.peakAbsSample, 0)
        XCTAssertEqual(adapter.nonSilentCallbacks, 0)

        // Stop async output thread so we can run deterministic single-pull mid-pull revocation & ABA tests!
        output.stopOutput(token: 1)
        XCTAssertTrue(adapter.prepareForDeviceCallbacks(timing: StreamTiming(fmtOut, buffer: 0.01, latency: 0)))

        let frames = 480
        let sampleCount = frames * fmtOut.channels
        let buf = UnsafeMutablePointer<Int16>.allocate(capacity: sampleCount)
        defer { buf.deallocate() }

        func bufferAllZero() -> Bool {
            for i in 0..<sampleCount where buf[i] != 0 { return false }
            return true
        }

        // 3. Closed before pull -> zeroes buffer!
        memset(buf, 0x55, sampleCount * MemoryLayout<Int16>.size)
        adapter.playoutPull(buf, frames, fmtOut)
        XCTAssertTrue(bufferAllZero(), "Device output must zero buffer when authorization is closed")

        // 4. Legitimate open -> passes real non-zero 1234 samples!
        let resOpen = auth.tryAuthorizeOnWorkQueue(collection: auth.beginStatisticsCollection())
        XCTAssertEqual(resOpen, .authorized(newlyVerified: true, opened: true))
        memset(buf, 0, sampleCount * MemoryLayout<Int16>.size)
        adapter.playoutPull(buf, frames, fmtOut)
        XCTAssertEqual(buf[0], 1234)
        XCTAssertEqual(buf[sampleCount - 1], 1234)

        // 5. Revoked MID-PULL (open before pull, revoked during getPlayoutData) -> MUST zero entire buffer!
        midPullAction.withLock {
            $0 = {
                clockNs.withLock { $0 += 100_000_000 }
                _ = auth.revoke()
            }
        }
        adapter.playoutPull(buf, frames, fmtOut)
        midPullAction.withLock { $0 = nil }
        XCTAssertTrue(bufferAllZero(), "Revocation mid-pull must zero the entire output buffer")

        // 6. ABA change MID-PULL (open at epoch E before pull -> revoked to E+1 -> immediately re-authorized at E+1 during pull):
        //    both before & after have openBit == 1, but epoch changed (before != after) -> MUST zero entire buffer!
        clockNs.withLock { $0 += 100_000_000 }
        let reopen1 = auth.tryAuthorizeOnWorkQueue(collection: auth.beginStatisticsCollection())
        XCTAssertEqual(reopen1, .authorized(newlyVerified: true, opened: true))
        midPullAction.withLock {
            $0 = {
                clockNs.withLock { $0 += 100_000_000 }
                _ = auth.revoke()
                clockNs.withLock { $0 += 100_000_000 }
                _ = auth.tryAuthorizeOnWorkQueue(collection: auth.beginStatisticsCollection())
            }
        }
        adapter.playoutPull(buf, frames, fmtOut)
        midPullAction.withLock { $0 = nil }
        XCTAssertTrue(auth.isOpen, "Auth should be open at new epoch after ABA")
        XCTAssertTrue(bufferAllZero(), "Mid-pull ABA epoch change (before != after) must zero entire output buffer")

        // 7. Opened MID-PULL (closed before pull -> opened during getPlayoutData) -> MUST zero entire buffer!
        clockNs.withLock { $0 += 100_000_000 }
        _ = auth.revoke()
        midPullAction.withLock {
            $0 = {
                clockNs.withLock { $0 += 100_000_000 }
                _ = auth.tryAuthorizeOnWorkQueue(collection: auth.beginStatisticsCollection())
            }
        }
        adapter.playoutPull(buf, frames, fmtOut)
        midPullAction.withLock { $0 = nil }
        XCTAssertTrue(auth.isOpen)
        XCTAssertTrue(bufferAllZero(), "Pull started while authorization was closed must zero output even if opened mid-pull")

        // 8. Next steady pull with authorization open & unchanged -> passes audio AND performs ZERO heap allocations!
        adapter.playoutPull(buf, frames, fmtOut)
        XCTAssertEqual(buf[0], 1234)

        // Remove hook before checking RT allocations (zero locks, zero allocations on audio thread!).
        del.onPlayoutPullFilled = nil
        let delClean = FakeADMDelegate(); delClean.device = adapter
        XCTAssertTrue(adapter.initialize(with: delClean))
        XCTAssertTrue(adapter.initializePlayout())
        XCTAssertTrue(adapter.startPlayout())
        XCTAssertTrue(adapter.prepareForDeviceCallbacks(timing: StreamTiming(fmtOut, buffer: 0.01, latency: 0)))
        // Warm up once, then measure ZERO heap allocations with a while loop (avoiding debug Range iterator).
        let devicePull = adapter.playoutPull
        devicePull(buf, frames, fmtOut)
        let allocsOpen = countHeapAllocationsOnCurrentThread {
            var i = 0
            while i < 500 {
                devicePull(buf, frames, fmtOut)
                i &+= 1
            }
        }
        _ = auth.revoke()
        let allocsClosed = countHeapAllocationsOnCurrentThread {
            var i = 0
            while i < 500 {
                devicePull(buf, frames, fmtOut)
                i &+= 1
            }
        }
        XCTAssertEqual(allocsOpen, 0, "Authorized device-output pull must perform ZERO heap allocations")
        XCTAssertEqual(allocsClosed, 0, "Zeroed closed device-output pull must perform ZERO heap allocations")

        adapter.detach()
        _ = adapter.stopPlayout()
        _ = adapter.terminateDevice()
    }

    // MARK: - Capture double-read of full gate words & bounded control-side quiescence

    func testCaptureRechecksFullGateWordsBeforeDeliveryQuiescesAdmittedDeliveriesAndReportsTimeoutWithZeroRTAllocations() throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 1777, count: 480)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 100_000_000_000)
        let timeoutReports = OSAllocatedUnfairLock<[RevocationQuiesceResult]>(initialState: [])

        let auth = LinkAudioAuthorization(
            externalGateEnabled: true,
            statsCacheLifetimeNs: 60_000_000,
            quiesceTimeoutNs: 100_000_000, // 100 ms production bound (resilient to TSan/simulator jitter)
            onQuiesceTimeout: { res in
                timeoutReports.withLock { $0.append(res) }
            },
            monotonicClockNs: { clockNs.withLock { $0 } }
        )

        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0),
            initiallyActive: true
        )
        guard let adapter = fanOut.makeAdapter() else {
            XCTFail("Expected capture adapter")
            return
        }
        defer { adapter.detach() }

        let enteredDeliver = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let del = FakeADMDelegate()
        del.device = adapter
        del.onRecordedDataEntered = {
            if let fn = enteredDeliver.withLock({ $0 }) { fn() }
        }
        adapter.bindLinkAuthorization(auth) { open in
            let (seq, epoch) = auth.beginExternalGateChange(open)
            if !open { _ = auth.waitForAdmittedDeliveriesToEnd() }
            _ = auth.applyExternalGateOnWorkQueue(sequence: seq, open: open, entryEpoch: epoch)
        }
        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializeRecording())
        XCTAssertTrue(adapter.startRecording())

        // Authorize initial epoch.
        XCTAssertEqual(
            auth.tryAuthorizeOnWorkQueue(collection: auth.beginStatisticsCollection()),
            .authorized(newlyVerified: true, opened: true)
        )

        // Case A: Callback suspended AFTER first full-word read & buffer build, revoked BEFORE second read -> 0 delivered!
        do {
            let pausedPreRecheck = DispatchSemaphore(value: 0)
            let resumePreRecheck = DispatchSemaphore(value: 0)
            adapter.setTestingHookBeforeDeliveryRecheck {
                pausedPreRecheck.signal()
                _ = resumePreRecheck.wait(timeout: .now() + .seconds(10))
            }

            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 1)
                }
                audioDone.signal()
            }
            XCTAssertEqual(pausedPreRecheck.wait(timeout: .now() + .seconds(10)), .success)

            // Revoke while audio thread is paused between buffer build and second full-word read!
            clockNs.withLock { $0 += 10_000_000 }
            let rev = auth.revoke()
            XCTAssertTrue(rev.quiesce.completed)
            XCTAssertFalse(rev.quiesce.exceededTimeout)

            resumePreRecheck.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(10)), .success)
            adapter.setTestingHookBeforeDeliveryRecheck(nil)
            XCTAssertEqual(del.deliveredCallbacks.load(), 0, "Callback suspended before recheck must deliver 0 samples after revocation")
        }

        // Case B: ABA epoch change while callback is suspended before second full-word read -> STILL 0 delivered!
        do {
            clockNs.withLock { $0 += 100_000_000 }
            XCTAssertEqual(
                auth.tryAuthorizeOnWorkQueue(collection: auth.beginStatisticsCollection()),
                .authorized(newlyVerified: true, opened: true)
            )
            let pausedABA = DispatchSemaphore(value: 0)
            let resumeABA = DispatchSemaphore(value: 0)
            adapter.setTestingHookBeforeDeliveryRecheck {
                pausedABA.signal()
                _ = resumeABA.wait(timeout: .now() + .seconds(10))
            }

            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 2)
                }
                audioDone.signal()
            }
            XCTAssertEqual(pausedABA.wait(timeout: .now() + .seconds(10)), .success)

            // Revoke AND immediately re-authorize at a NEW epoch (openBit == 1 again, but epoch changed)!
            clockNs.withLock { $0 += 10_000_000 }
            _ = auth.revoke()
            clockNs.withLock { $0 += 100_000_000 }
            XCTAssertEqual(
                auth.tryAuthorizeOnWorkQueue(collection: auth.beginStatisticsCollection()),
                .authorized(newlyVerified: true, opened: true)
            )
            XCTAssertTrue(auth.isOpen)

            resumeABA.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(10)), .success)
            adapter.setTestingHookBeforeDeliveryRecheck(nil)
            XCTAssertEqual(del.deliveredCallbacks.load(), 0, "Full-word recheck must catch ABA epoch change and deliver 0 samples")
        }

        // Case C: Already-admitted delivery executing inside WebRTC deliver block -> control-side revocation
        // WAITS until admitted delivery ends before declaring revocation complete!
        // Uses a generous quiesce bound on a dedicated authorization instance so slow CI scheduling
        // cannot trip the 100 ms timeout before `releaseDeliver.signal()` (Case D verifies the 100 ms bound).
        do {
            let authC = LinkAudioAuthorization(
                externalGateEnabled: true,
                statsCacheLifetimeNs: 60_000_000,
                quiesceTimeoutNs: 10_000_000_000,
                monotonicClockNs: { clockNs.withLock { $0 } }
            )
            let fanOutC = CaptureFanOut(
                initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0),
                initiallyActive: true
            )
            guard let adapterC = fanOutC.makeAdapter() else {
                XCTFail("Expected capture adapter for Case C")
                return
            }
            defer { adapterC.detach() }

            let insideDeliver = DispatchSemaphore(value: 0)
            let releaseDeliver = DispatchSemaphore(value: 0)
            let delC = FakeADMDelegate()
            delC.device = adapterC
            delC.onRecordedDataEntered = {
                insideDeliver.signal()
                _ = releaseDeliver.wait(timeout: .now() + .seconds(10))
            }
            adapterC.bindLinkAuthorization(authC) { open in
                let (seq, epoch) = authC.beginExternalGateChange(open)
                if !open { _ = authC.waitForAdmittedDeliveriesToEnd() }
                _ = authC.applyExternalGateOnWorkQueue(sequence: seq, open: open, entryEpoch: epoch)
            }
            XCTAssertTrue(adapterC.initialize(with: delC))
            XCTAssertTrue(adapterC.initializeRecording())
            XCTAssertTrue(adapterC.startRecording())
            XCTAssertEqual(
                authC.tryAuthorizeOnWorkQueue(collection: authC.beginStatisticsCollection()),
                .authorized(newlyVerified: true, opened: true)
            )

            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOutC.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 3)
                }
                audioDone.signal()
            }
            XCTAssertEqual(insideDeliver.wait(timeout: .now() + .seconds(10)), .success)
            XCTAssertEqual(authC.admittedDeliveriesCount, 1)

            // Control thread revokes while admitted delivery is active: MUST wait (not return early)!
            let revokeCompletedFlag = RTAtomicInt32(0)
            let revokeDone = DispatchSemaphore(value: 0)
            let revokeResultBox = OSAllocatedUnfairLock<RevocationQuiesceResult?>(initialState: nil)
            DispatchQueue.global().async {
                clockNs.withLock { $0 += 10_000_000 }
                let rev = authC.revoke()
                revokeResultBox.withLock { $0 = rev.quiesce }
                revokeCompletedFlag.store(1)
                revokeDone.signal()
            }

            XCTAssertTrue(
                waitUntil(timeout: 10.0) { !authC.isOpen },
                "Authorization word must close immediately when revoke() starts"
            )
            // Revocation must stay blocked waiting on the admitted delivery until released.
            XCTAssertEqual(
                revokeDone.wait(timeout: .now() + .milliseconds(50)),
                .timedOut,
                "Revocation must NOT declare complete while admitted delivery is still running"
            )
            XCTAssertEqual(revokeCompletedFlag.load(), 0, "Revocation must NOT declare complete while admitted delivery is still running")

            // Release admitted delivery -> revocation completes cleanly right away!
            releaseDeliver.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(10)), .success)
            XCTAssertEqual(revokeDone.wait(timeout: .now() + .seconds(10)), .success)

            let qRes = revokeResultBox.withLock { $0 }
            XCTAssertEqual(qRes?.completed, true)
            XCTAssertEqual(qRes?.exceededTimeout, false)
            XCTAssertEqual(qRes?.remainingAdmitted, 0)
            XCTAssertEqual(authC.quiesceTimeoutCount, 0)
            XCTAssertEqual(delC.deliveredCallbacks.load(), 1)
        }

        // Case D: Admitted delivery exceeds quiesceTimeoutNs (100 ms) -> bounded return AND reported!
        do {
            _ = auth.revoke()
            clockNs.withLock { $0 += 100_000_000 }
            XCTAssertEqual(
                auth.tryAuthorizeOnWorkQueue(collection: auth.beginStatisticsCollection()),
                .authorized(newlyVerified: true, opened: true)
            )
            let insideStuck = DispatchSemaphore(value: 0)
            let releaseStuck = DispatchSemaphore(value: 0)
            enteredDeliver.withLock {
                $0 = {
                    insideStuck.signal()
                    _ = releaseStuck.wait(timeout: .now() + .seconds(10))
                }
            }

            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt, hostTime: 4)
                }
                audioDone.signal()
            }
            XCTAssertEqual(insideStuck.wait(timeout: .now() + .seconds(10)), .success)

            clockNs.withLock { $0 += 10_000_000 }
            let rev = auth.revoke()
            XCTAssertFalse(rev.quiesce.completed)
            XCTAssertTrue(rev.quiesce.exceededTimeout, "Exceeding quiesce bound must be reported")
            XCTAssertEqual(rev.quiesce.remainingAdmitted, 1)
            XCTAssertGreaterThanOrEqual(rev.quiesce.waitedNs, 100_000_000)
            XCTAssertEqual(auth.quiesceTimeoutCount, 1)
            XCTAssertEqual(timeoutReports.withLock { $0.count }, 1)
            // after exceeding the 100 ms bound, authorization MUST fail closed permanently!
            XCTAssertTrue(auth.isPermanentlyRevoked)
            XCTAssertEqual(auth.revocationState, .failedClosed)
            clockNs.withLock { $0 += 100_000_000 }
            XCTAssertEqual(
                auth.tryAuthorizeOnWorkQueue(collection: auth.beginStatisticsCollection()),
                .permanentlyClosed,
                "Failed-closed authorization must NEVER reopen after exceeding quiesce bound"
            )

            releaseStuck.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(10)), .success)
            enteredDeliver.withLock { $0 = nil }
            XCTAssertEqual(auth.admittedDeliveriesCount, 0)
        }

        // Case E: Zero heap allocations on audio thread for BOTH authorized and closed double-read capture path!
        do {
            let authFresh = LinkAudioAuthorization(
                externalGateEnabled: true,
                statsCacheLifetimeNs: 60_000_000,
                quiesceTimeoutNs: 100_000_000,
                monotonicClockNs: { clockNs.withLock { $0 } }
            )
            let delClean = FakeADMDelegate(); delClean.device = adapter
            adapter.bindLinkAuthorization(authFresh) { open in
                let (seq, epoch) = authFresh.beginExternalGateChange(open)
                if !open { _ = authFresh.completeRevocationQuiescence(forEpoch: epoch) }
                _ = authFresh.applyExternalGateOnWorkQueue(sequence: seq, open: open, entryEpoch: epoch)
            }
            XCTAssertTrue(adapter.initialize(with: delClean))
            XCTAssertTrue(adapter.initializeRecording())
            XCTAssertTrue(adapter.startRecording())

            clockNs.withLock { $0 += 100_000_000 }
            XCTAssertEqual(
                authFresh.tryAuthorizeOnWorkQueue(collection: authFresh.beginStatisticsCollection()),
                .authorized(newlyVerified: true, opened: true)
            )
            // Warm up once, then measure 500 deliveries open & 500 closed with ZERO heap allocations!
            samples.withUnsafeBufferPointer { buf in
                let ptr = buf.baseAddress!
                fanOut.deliver(samples: ptr, frames: 480, format: fmt, hostTime: 10)
                let allocsOpen = countHeapAllocationsOnCurrentThread {
                    var i = 0
                    while i < 500 {
                        fanOut.deliver(samples: ptr, frames: 480, format: fmt, hostTime: UInt64(i))
                        i &+= 1
                    }
                }
                XCTAssertEqual(allocsOpen, 0, "Authorized capture delivery with double full-word read must perform ZERO heap allocations")

                _ = authFresh.revoke()
                let allocsClosed = countHeapAllocationsOnCurrentThread {
                    var i = 0
                    while i < 500 {
                        fanOut.deliver(samples: ptr, frames: 480, format: fmt, hostTime: UInt64(i))
                        i &+= 1
                    }
                }
                XCTAssertEqual(allocsClosed, 0, "Closed capture delivery check must perform ZERO heap allocations")
            }
            XCTAssertEqual(delClean.deliveredCallbacks.load(), 501)
        }
    }

    // MARK: - Attach binds slot before publish and reconciles versioned stream snapshot

    func testAttachConcurrentWithStreamRestartReconcilesNewTimingAndActiveState() {
        let fmt48 = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmt44 = PCMFormat(sampleRate: 44_100, channels: 1)
        let initialTiming = StreamTiming(fmt48, buffer: 0.01, latency: 0.004)
        let newTiming = StreamTiming(fmt44, buffer: 256.0 / 44_100.0, latency: 0.008)

        // Case A: Stream restart COMPLETES between bindToFanOutSlot and publishing `.occupied`.
        do {
            let fanOut = CaptureFanOut(initialTiming: initialTiming, initiallyActive: false)
            let pausedBeforePublish = DispatchSemaphore(value: 0)
            let resumePublish = DispatchSemaphore(value: 0)

            fanOut.testingHookAfterBindBeforePublish = {
                pausedBeforePublish.signal()
                _ = resumePublish.wait(timeout: .now() + .seconds(10))
            }

            let adapterBox = OSAllocatedUnfairLock<CaptureDeviceAdapter?>(initialState: nil)
            let attachDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                let adapter = fanOut.makeAdapter()
                adapterBox.withLock { $0 = adapter }
                attachDone.signal()
            }

            // Wait until attach has bound the slot with stale snapshot (48 kHz, inactive, v1) and paused before publish!
            XCTAssertEqual(pausedBeforePublish.wait(timeout: .now() + .seconds(10)), .success)

            // Concurrent stream restart finishes completely with (44.1 kHz, active, v3)!
            fanOut.handleStreamEvent(.willStart(newTiming, onDevice: true))
            XCTAssertTrue(fanOut.isStreamActive)
            XCTAssertEqual(fanOut.currentTiming.format.sampleRate, 44_100)

            // Resume attach: MUST publish and reconcile with versioned snapshot (44.1 kHz, active) — NOT stay at stale (48 kHz, inactive)!
            resumePublish.signal()
            XCTAssertEqual(attachDone.wait(timeout: .now() + .seconds(10)), .success)
            fanOut.testingHookAfterBindBeforePublish = nil

            guard let adapter = adapterBox.withLock({ $0 }) else {
                XCTFail("Expected attached adapter")
                return
            }
            defer { adapter.detach() }

            XCTAssertEqual(adapter.deviceInputSampleRate, 44_100, "Attach must reconcile new stream timing rather than keeping stale 48 kHz")
            XCTAssertTrue(adapter.gate.isStreamActiveForTesting, "Attach must reconcile streamActive=true rather than staying silent")

            let del = FakeADMDelegate(); del.device = adapter
            XCTAssertTrue(adapter.initialize(with: del))
            XCTAssertTrue(adapter.initializeRecording())
            XCTAssertTrue(adapter.startRecording())
            adapter.setGate(true)

            let samples = [Int16](repeating: 900, count: 256)
            samples.withUnsafeBufferPointer { buf in
                for _ in 0..<5 {
                    fanOut.deliver(samples: buf.baseAddress!, frames: 256, format: fmt44, hostTime: mach_absolute_time())
                }
            }
            XCTAssertEqual(del.deliveredCallbacks.load(), 5, "Capture must deliver immediately without needing another stream restart")
        }

        // Case B: Stream restart STARTS before publish and COMPLETES after publish (overlapping mid-restart).
        do {
            let fanOut = CaptureFanOut(initialTiming: initialTiming, initiallyActive: false)
            let midRestartEntered = DispatchSemaphore(value: 0)
            let resumeRestart = DispatchSemaphore(value: 0)

            fanOut.testingHookMidStreamRestart = {
                midRestartEntered.signal()
                _ = resumeRestart.wait(timeout: .now() + .seconds(10))
            }

            let restartDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                fanOut.handleStreamEvent(.willStart(newTiming, onDevice: true))
                restartDone.signal()
            }
            XCTAssertEqual(midRestartEntered.wait(timeout: .now() + .seconds(10)), .success)

            // Attach publishes while `.willStart` is mid-flight (Phase 1 set active=false, Phase 3 hasn't set active=true yet).
            guard let adapter = fanOut.makeAdapter() else {
                XCTFail("Expected adapter")
                return
            }
            defer { adapter.detach() }
            let del = FakeADMDelegate(); del.device = adapter
            XCTAssertTrue(adapter.initialize(with: del))
            XCTAssertTrue(adapter.initializeRecording())
            XCTAssertTrue(adapter.startRecording())
            adapter.setGate(true)

            // Let Phase 3 of `.willStart` finish: it must notify & activate the newly published adapter!
            resumeRestart.signal()
            XCTAssertEqual(restartDone.wait(timeout: .now() + .seconds(10)), .success)
            fanOut.testingHookMidStreamRestart = nil

            XCTAssertEqual(adapter.deviceInputSampleRate, 44_100)
            XCTAssertTrue(adapter.gate.isStreamActiveForTesting)
            let samples = [Int16](repeating: 900, count: 256)
            samples.withUnsafeBufferPointer { buf in
                for _ in 0..<5 {
                    fanOut.deliver(samples: buf.baseAddress!, frames: 256, format: fmt44, hostTime: mach_absolute_time())
                }
            }
            XCTAssertEqual(del.deliveredCallbacks.load(), 5, "Mid-restart attached adapter must deliver cleanly once restart finishes")
        }
    }

    // MARK: - / R1–R2: Nonblocking stream stop & deferred capture reclamation

    func testCaptureWillStopWaitInterruptedImmediatelyByAbandonment() {
        let fmt48 = PCMFormat(sampleRate: 48_000, channels: 1)

        // Subcase A: `.willStop` NEVER waits on a stalled callback (R2), and `retireSynchronously()`
        // permanently retires the gate in one atomic step without blocking (R1).
        do {
            let slot = CaptureFanOutSlot()
            let gen = slot.claimOwnership()
            let longGate = CaptureAudioGate(
                requiresBoundaryVerification: false,
                externalGateEnabled: true,
                quiesceTimeoutNs: 5_000_000_000,
                initialTiming: StreamTiming(fmt48, buffer: 0.01, latency: 0)
            )
            longGate.bindSlot(index: 0, slot: slot, ownershipGeneration: gen, timing: StreamTiming(fmt48, buffer: 0.01, latency: 0), streamActive: true)

            let del = FakeADMDelegate()
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            del.onRecordedDataEntered = {
                entered.signal()
                _ = release.wait(timeout: .now() + .seconds(5))
            }
            XCTAssertTrue(longGate.initializeDevice(with: del))
            XCTAssertTrue(longGate.initializeRecording())
            let prep = longGate.beginStartRecording()
            XCTAssertTrue(prep.ok)
            longGate.commitStartRecording(startGeneration: prep.startGeneration)
            XCTAssertTrue(longGate.isGateOpen)

            let samples = [Int16](repeating: 777, count: 480)
            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    slot.tryDeliverOnAudioThread(samples: buf.baseAddress!, frames: 480, format: fmt48, hostTime: 1)
                }
                audioDone.signal()
            }
            XCTAssertEqual(entered.wait(timeout: .now() + .seconds(2)), .success)

            let tStop0 = DispatchTime.now().uptimeNanoseconds
            longGate.handleStreamWillStop()
            let willStopMs = Double(DispatchTime.now().uptimeNanoseconds - tStop0) / 1_000_000.0
            XCTAssertLessThan(willStopMs, 50.0, ".willStop must never wait on stalled callbacks, took \(willStopMs) ms")

            let tRet0 = DispatchTime.now().uptimeNanoseconds
            XCTAssertTrue(longGate.retireSynchronously())
            let retireMs = Double(DispatchTime.now().uptimeNanoseconds - tRet0) / 1_000_000.0
            XCTAssertLessThan(retireMs, 50.0, "retireSynchronously must never wait, took \(retireMs) ms")
            XCTAssertFalse(slot.clearAlreadyDrained(ownerGeneration: gen), "Slot cannot clear while callback is in flight")

            release.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            XCTAssertTrue(slot.clearAlreadyDrained(ownerGeneration: gen))
            longGate.finishReclamationAfterDrain()
            XCTAssertEqual(longGate.lifecycle, .reclaimed)
        }

        // Subcase B: Full CaptureFanOut + CaptureDeviceAdapter `.willStop` + `detach()` return
        // immediately while callback is stalled; background `reclaimQueue` frees the slot only after exit.
        do {
            let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt48, buffer: 0.01, latency: 0), initiallyActive: true)
            guard let adapter = fanOut.makeAdapter() else {
                XCTFail("Expected adapter")
                return
            }

            let del = FakeADMDelegate()
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            del.onRecordedDataEntered = {
                entered.signal()
                _ = release.wait(timeout: .now() + .seconds(3))
            }
            del.device = adapter
            XCTAssertTrue(adapter.initialize(with: del))
            XCTAssertTrue(adapter.initializeRecording())
            XCTAssertTrue(adapter.startRecording())
            adapter.setGate(true)

            let samples = [Int16](repeating: 777, count: 480)
            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .default).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt48, hostTime: 1)
                }
                audioDone.signal()
            }
            XCTAssertEqual(entered.wait(timeout: .now() + .seconds(2)), .success)

            let t0 = DispatchTime.now().uptimeNanoseconds
            fanOut.handleStreamEvent(.willStop)
            adapter.detach()
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            XCTAssertLessThan(elapsedMs, 50.0, ".willStop + detach must return immediately, took \(elapsedMs) ms")
            XCTAssertEqual(fanOut.attachedConsumerCount, 0)
            XCTAssertEqual(fanOut.retiredSlotCountForTesting, 1)

            release.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            fanOut.waitForReclaimForTesting()
            XCTAssertEqual(fanOut.retiredSlotCountForTesting, 0)
            XCTAssertEqual(adapter.gate.lifecycle, .reclaimed)
        }
    }

    /// Forced queue-interleaving test for `PlayoutRouter` + nonblocking-`replacePull` `LoopbackOutput`
    /// exercising simultaneous route change, device rebuild, drain transition, and unregister.
    func testPlayoutRouterForcedInterleavingsRouteChangeRebuildDrainAndUnregister() {
        final class StrictLockOrderOutput: LoopbackOutput, @unchecked Sendable {
            let outputControlQueue = DispatchQueue(label: "test.strict.output.control")
            private let outputControlKey = DispatchSpecificKey<UInt8>()
            private let pullLock = NSLock()
            private var currentPull: PlayoutPull?
            private let stateLock = OSAllocatedUnfairLock<(@Sendable (StreamEvent) -> Void)?>(initialState: nil)
            let onBeforeStreamEvent = OSAllocatedUnfairLock<(@Sendable (StreamEvent) -> Void)?>(initialState: nil)

            var levelDBFS: Float { -120.0 }
            var onState: (@Sendable (UInt64, OutputState) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
                get { stateLock.withLock { $0 } }
                set { stateLock.withLock { $0 = newValue } }
            }

            init() {
                outputControlQueue.setSpecific(key: outputControlKey, value: 1)
            }

            func replacePull(_ pull: PlayoutPull?) {
                // Nonblocking with respect to `outputControlQueue`: swaps pull synchronously
                // and schedules drain sync asynchronously (never `outputControlQueue.sync`).
                pullLock.lock()
                currentPull = pull
                pullLock.unlock()
                if DispatchQueue.getSpecific(key: outputControlKey) == nil {
                    outputControlQueue.async { /* async drain reconciliation */ }
                }
            }

            func setRunning(_ running: Bool, token: UInt64) {}

            func emitOnOutputControlQueue(_ event: StreamEvent) {
                outputControlQueue.async {
                    let hook = self.onBeforeStreamEvent.withLock { $0 }
                    hook?(event)
                    let cb = self.stateLock.withLock { $0 }
                    cb?(event)
                }
            }

            func pullOnce(frames: Int = 480) {
                pullLock.lock()
                let p = currentPull
                pullLock.unlock()
                guard let p else { return }
                var buf = [Int16](repeating: 0, count: frames * 2)
                buf.withUnsafeMutableBufferPointer { ptr in
                    p(ptr.baseAddress!, frames, PCMFormat(sampleRate: 48_000, channels: 2))
                }
            }
        }

        #if DEBUG
        PlayoutRouter.resetResourceHighWaterMarks()
        #endif
        let output = StrictLockOrderOutput()
        let router = PlayoutRouter(output: output)
        let a = router.makeAdapter()
        let b = router.makeAdapter()
        let delA = FakeADMDelegate(); delA.device = a
        let delB = FakeADMDelegate(); delB.device = b
        XCTAssertTrue(a.initialize(with: delA)); XCTAssertTrue(a.initializePlayout()); XCTAssertTrue(a.startPlayout())
        XCTAssertTrue(b.initialize(with: delB)); XCTAssertTrue(b.initializePlayout()); XCTAssertTrue(b.startPlayout())

        let fmt = PCMFormat(sampleRate: 48_000, channels: 2)
        let deviceTiming = StreamTiming(fmt, buffer: 512.0 / 48_000.0, latency: 0.005)
        let drainTiming = StreamTiming(fmt, buffer: 480.0 / 48_000.0, latency: 0.0)

        let startedSem = DispatchSemaphore(value: 0)
        output.emitOnOutputControlQueue(.willStart(deviceTiming, onDevice: true))
        output.outputControlQueue.async { startedSem.signal() }
        XCTAssertEqual(startedSem.wait(timeout: .now() + .seconds(10)), .success)
        router.route(to: a)
        router.waitForReconcileForTesting()
        output.pullOnce()

        // Force outputControlQueue to pause right before entering PlayoutRouter during rebuild `.willStop`
        // while another thread simultaneously switches route A -> B and unregisters A!
        let rebuildEntered = DispatchSemaphore(value: 0)
        let releaseRebuild = DispatchSemaphore(value: 0)
        output.onBeforeStreamEvent.withLock {
            $0 = { event in
                if case .willStop = event {
                    rebuildEntered.signal()
                    _ = releaseRebuild.wait(timeout: .now() + .seconds(10))
                }
            }
        }
        output.emitOnOutputControlQueue(.willStop)
        XCTAssertEqual(rebuildEntered.wait(timeout: .now() + .seconds(10)), .success)

        let concurrentGroup = DispatchGroup()
        concurrentGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { concurrentGroup.leave() }
            releaseRebuild.signal()
            router.route(to: b)
            router.unregister(a)
        }
        // Also emit drain -> device rebuild transitions on outputControlQueue right after.
        output.onBeforeStreamEvent.withLock { $0 = nil }
        output.emitOnOutputControlQueue(.willStart(drainTiming, onDevice: false))
        output.emitOnOutputControlQueue(.willStop)
        output.emitOnOutputControlQueue(.willStart(deviceTiming, onDevice: true))
        let settledSem = DispatchSemaphore(value: 0)
        output.outputControlQueue.async { settledSem.signal() }

        XCTAssertEqual(concurrentGroup.wait(timeout: .now() + .seconds(10)), .success)
        XCTAssertEqual(settledSem.wait(timeout: .now() + .seconds(10)), .success)

        // Drive pulls and confirm B is routed cleanly with zero deadlocks and <= 1 installed pull.
        router.waitForReconcileForTesting()
        output.pullOnce()
        XCTAssertEqual(router.routedAdapter, b)
        #if DEBUG
        let counters = PlayoutRouter.resourceCounters()
        XCTAssertLessThanOrEqual(counters.maxInstalledRouterPulls, 1)
        XCTAssertLessThanOrEqual(counters.maxConcurrentDevicePulls, 1)
        #endif

        router.route(to: nil)
        router.unregister(b)
        output.emitOnOutputControlQueue(.willStop)
        let stopSem = DispatchSemaphore(value: 0)
        output.outputControlQueue.async { stopSem.signal() }
        XCTAssertEqual(stopSem.wait(timeout: .now() + .seconds(10)), .success)
        _ = a.stopPlayout(); _ = a.terminateDevice()
        _ = b.stopPlayout(); _ = b.terminateDevice()
        router.waitForReclaimForTesting()
        #if DEBUG
        XCTAssertEqual(PlayoutRouter.resourceCounters().installedRouterPulls, 0)
        XCTAssertEqual(PlayoutRouter.resourceCounters().activeDeviceRenderLeases, 0)
        XCTAssertEqual(PlayoutRouter.resourceCounters().concurrentDevicePulls, 0)
        #endif
    }

    // MARK: - (R1–R4): Playout rebuild deterministic tests

    /// Real waiting `LoopbackOutput` whose `replacePull` genuinely waits for any in-flight audio
    /// reader of the previous pull to exit (mirroring `BlackHoleOutput` + `CMicOutputRT.c`).
    private final class RealWaitingLoopbackOutput: LoopbackOutput, @unchecked Sendable {
        private final class SlotBox: @unchecked Sendable {
            let pull: PlayoutPull
            let readers = RTAtomicInt32(0)
            init(_ pull: @escaping PlayoutPull) { self.pull = pull }
        }

        private let swapLock = NSLock()
        private let activeSlotLock = OSAllocatedUnfairLock<SlotBox?>(initialState: nil)
        private let streamEventLock = OSAllocatedUnfairLock<(@Sendable (StreamEvent) -> Void)?>(initialState: nil)
        let replacePullWaitEntered = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let replacePullCompletedCount = RTAtomicInt32(0)

        var levelDBFS: Float { -120.0 }
        var onState: (@Sendable (UInt64, OutputState) -> Void)?
        var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
            get { streamEventLock.withLock { $0 } }
            set { streamEventLock.withLock { $0 = newValue } }
        }

        func setRunning(_ running: Bool, token: UInt64) {}

        func emitStreamEvent(_ event: StreamEvent) {
            let cb = streamEventLock.withLock { $0 }
            cb?(event)
        }

        /// Swaps the active pull and waits indefinitely until `oldSlot.readers == 0` (exact `BlackHoleOutput` semantics).
        func replacePull(_ pull: PlayoutPull?) {
            swapLock.lock()
            defer { swapLock.unlock() }
            let nextBox = pull.map { SlotBox($0) }
            let oldBox = activeSlotLock.withLock { cur -> SlotBox? in
                let prev = cur
                cur = nextBox
                return prev
            }
            if let oldBox, oldBox.readers.load() > 0 {
                let hook = replacePullWaitEntered.withLock { $0 }
                hook?()
                while oldBox.readers.load() > 0 {
                    usleep(500)
                }
            }
            replacePullCompletedCount.addAndFetch(1)
        }

        /// Executes one pull on the currently installed slot, incrementing `readers` for its full duration.
        @discardableResult
        func pullOnce(frames: Int = 480, format: PCMFormat = PCMFormat(sampleRate: 48_000, channels: 2)) -> Int16 {
            let box: SlotBox? = activeSlotLock.withLock { slot -> SlotBox? in
                guard let slot else { return nil }
                slot.readers.addAndFetch(1)
                return slot
            }
            guard let box else { return 0 }
            defer { box.readers.addAndFetch(-1) }
            var buf = [Int16](repeating: 0, count: frames * format.channels)
            buf.withUnsafeMutableBufferPointer { ptr in
                box.pull(ptr.baseAddress!, frames, format)
            }
            return buf.first ?? 0
        }
    }

    /// R1 + R2 + R3: Receiver teardown (`unregister` / `detach` / `RTCLink.close`)
    /// MUST NOT block when the installed pull is stalled inside a real waiting `LoopbackOutput.replacePull`.
    /// Retiring is atomic (new entries get silence immediately), dependencies stay alive until the
    /// stalled reader exits, and background reclamation finishes cleanly afterward.
    func testWaitingOutputTeardownNeverBlocksAndReclaimsAfterStalledReaderExits() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 2)
        let timing = StreamTiming(fmt, buffer: 0.01, latency: 0)
        let output = RealWaitingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        let adapter = router.makeAdapter()

        let readerInPull = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        let replaceWaiting = DispatchSemaphore(value: 0)
        output.replacePullWaitEntered.withLock { $0 = { replaceWaiting.signal() } }

        weak var weakADM: FakeADMDelegate?
        let armStall = RTAtomicInt32(0)
        let stalledOnce = RTAtomicInt32(0)
        let pullThreadDone = DispatchSemaphore(value: 0)
        do {
            let del = FakeADMDelegate()
            del.device = adapter
            del.playoutFillSample = 2345
            del.onPlayoutPullFilled = {
                if armStall.load() != 0 && stalledOnce.compareExchange(expected: 0, desired: 1) {
                    readerInPull.signal()
                    _ = releaseReader.wait(timeout: .now() + .seconds(5))
                }
            }
            weakADM = del
            XCTAssertTrue(adapter.initialize(with: del))
            XCTAssertTrue(adapter.initializePlayout())
            XCTAssertTrue(adapter.startPlayout())

            output.emitStreamEvent(.willStart(timing, onDevice: true))
            router.route(to: adapter)
            // Wait for adapter's initial drain thread exit + R4 promotion onto `output`.
            let readyDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
            var preStallSample: Int16 = 0
            while DispatchTime.now().uptimeNanoseconds < readyDeadline {
                preStallSample = output.pullOnce(frames: 480, format: fmt)
                if preStallSample == 2345 { break }
                usleep(2_000)
            }
            // Verify healthy pull passes non-zero audio before stall.
            XCTAssertEqual(preStallSample, 2345)

            // Hold a real reader inside the installed pull!
            armStall.store(1)
            DispatchQueue.global(qos: .default).async {
                _ = output.pullOnce(frames: 480, format: fmt)
                pullThreadDone.signal()
            }
            XCTAssertEqual(readerInPull.wait(timeout: .now() + .seconds(2)), .success)

            // Teardown MUST return immediately (< 50 ms) even though `output.replacePull(nil)` is
            // blocked waiting on the stalled reader!
            let t0 = DispatchTime.now().uptimeNanoseconds
            adapter.detach()
            let detachMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            XCTAssertLessThan(detachMs, 50.0, "detach() must never block on waiting output.replacePull, took \(detachMs) ms")
            XCTAssertEqual(adapter.lifecycle, .retired)
            XCTAssertNil(router.routedAdapter)

            // Wait until transitionQueue actually entered `output.replacePull(nil)`'s reader wait!
            XCTAssertEqual(replaceWaiting.wait(timeout: .now() + .seconds(2)), .success)

            // R1: A concurrent pull entering the retired adapter immediately gets pure silence.
            var probe = [Int16](repeating: 0x3333, count: 480 * 2)
            probe.withUnsafeMutableBufferPointer { ptr in
                adapter.pullOnAudioThread(buffer: ptr.baseAddress!, frames: 480, format: fmt)
            }
            XCTAssertTrue(probe.allSatisfy { $0 == 0 }, "Retired adapter must emit pure silence immediately")

            // Dependencies MUST remain retained while the stalled reader is still active (zero UAF)!
            XCTAssertNotNil(weakADM, "ADM delegate must stay retained until stalled reader exits and reclaimer drains")
        }

        // Release the stalled reader -> `replacePull(nil)` completes -> `reclaimQueue` clears & marks `.reclaimed`!
        releaseReader.signal()
        XCTAssertEqual(pullThreadDone.wait(timeout: .now() + .seconds(2)), .success)
        router.waitForReclaimForTesting()

        XCTAssertEqual(adapter.lifecycle, .reclaimed)
        XCTAssertNil(weakADM, "ADM delegate must be released once background reclaimer finishes")
        #if DEBUG
        XCTAssertEqual(PlayoutRouter.resourceCounters().installedRouterPulls, 0)
        XCTAssertEqual(PlayoutRouter.resourceCounters().activeDeviceRenderLeases, 0)
        #endif
    }

    /// R3: WebRTC ADM thread calling `terminateDevice()` at the exact same
    /// time as a route change / output restart MUST NEVER deadlock (zero circular synchronous wait).
    func testADMTerminationConcurrentWithRouteChangeAndOutputRestartNeverDeadlocks() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 2)
        let timing = StreamTiming(fmt, buffer: 0.01, latency: 0)
        let output = RealWaitingLoopbackOutput()
        let router = PlayoutRouter(output: output)

        for iter in 0..<40 {
            let a = router.makeAdapter()
            let b = router.makeAdapter()
            let delA = FakeADMDelegate(); delA.device = a; delA.playoutFillSample = 1111
            let delB = FakeADMDelegate(); delB.device = b; delB.playoutFillSample = 2222
            XCTAssertTrue(a.initialize(with: delA)); XCTAssertTrue(a.initializePlayout()); XCTAssertTrue(a.startPlayout())
            XCTAssertTrue(b.initialize(with: delB)); XCTAssertTrue(b.initializePlayout()); XCTAssertTrue(b.startPlayout())

            output.emitStreamEvent(.willStart(timing, onDevice: true))
            router.route(to: a)
            router.waitForReconcileForTesting()

            // Force ADM thread to run `a.terminateDevice()` while router concurrently switches A -> B
            // and restarts output (which dispatches ADM notifications onto the same ADM queue!).
            let admStart = DispatchSemaphore(value: 0)
            let bothDone = DispatchGroup()
            bothDone.enter()
            delA.admQueue.async {
                admStart.signal()
                XCTAssertTrue(a.terminateDevice())
                bothDone.leave()
            }
            bothDone.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                _ = admStart.wait(timeout: .now() + .seconds(2))
                router.route(to: b)
                if iter % 2 == 0 {
                    output.emitStreamEvent(.willStop)
                    output.emitStreamEvent(.willStart(timing, onDevice: true))
                }
                bothDone.leave()
            }

            XCTAssertEqual(bothDone.wait(timeout: .now() + .seconds(3)), .success, "iter \(iter): circular wait between ADM terminateDevice and route change/restart!")
            router.waitForReclaimForTesting()
            XCTAssertEqual(a.lifecycle, .reclaimed)
            XCTAssertEqual(router.routedAdapter, b)
            // Wait briefly for B's drain thread exit callback to complete R4 promotion onto `output`.
            let promoteDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
            var sample: Int16 = 0
            while DispatchTime.now().uptimeNanoseconds < promoteDeadline {
                sample = output.pullOnce(frames: 480, format: fmt)
                if sample == 2222 { break }
                usleep(2_000)
            }
            XCTAssertEqual(sample, 2222, "iter \(iter): healthy B must play after concurrent A termination")

            b.detach()
            output.emitStreamEvent(.willStop)
            router.waitForReclaimForTesting()
        }
    }

    /// R4: A temporary 150 ms stall on B's drain callback during promotion A -> B
    /// keeps A playing smoothly without silence, and automatically finishes switching to B once B's
    /// 150 ms stall ends — with sound coming back by itself! Also verifies single-adapter `.willStart`
    /// self-recovery after a 150 ms drain stall.
    func testTemporary150msDrainStallKeepsIncumbentPlayingAndRecoversSoundAutomatically() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 2)
        let timing = StreamTiming(fmt, buffer: 0.01, latency: 0)

        // Subcase A: A is playing on output, B's drain callback stalls for 150 ms when `route(to: b)` runs.
        do {
            let output = RealWaitingLoopbackOutput()
            let router = PlayoutRouter(output: output)
            let a = router.makeAdapter()
            let b = router.makeAdapter()
            let delA = FakeADMDelegate(); delA.device = a; delA.playoutFillSample = 1111
            let delB = FakeADMDelegate(); delB.device = b; delB.playoutFillSample = 2222

            // Arm a one-shot 150 ms stall hook on B BEFORE `initialize` (which captures `getPlayoutData`).
            let armBStall = RTAtomicInt32(0)
            let bStallEntered = DispatchSemaphore(value: 0)
            let stallOnce = RTAtomicInt32(0)
            delB.onPlayoutPullFilled = {
                if armBStall.load() != 0 && stallOnce.compareExchange(expected: 0, desired: 1) {
                    bStallEntered.signal()
                    usleep(150_000) // 150 ms temporary stall
                }
            }

            XCTAssertTrue(a.initialize(with: delA)); XCTAssertTrue(a.initializePlayout()); XCTAssertTrue(a.startPlayout())
            XCTAssertTrue(b.initialize(with: delB)); XCTAssertTrue(b.initializePlayout()); XCTAssertTrue(b.startPlayout())

            output.emitStreamEvent(.willStart(timing, onDevice: true))
            router.route(to: a)
            let aReadyDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
            var aSample: Int16 = 0
            while DispatchTime.now().uptimeNanoseconds < aReadyDeadline {
                aSample = output.pullOnce(frames: 480, format: fmt)
                if aSample == 1111 { break }
                usleep(2_000)
            }
            XCTAssertEqual(aSample, 1111, "A must be playing before switch")

            // Trigger B's 150 ms drain-callback stall!
            armBStall.store(1)
            XCTAssertEqual(bStallEntered.wait(timeout: .now() + .seconds(2)), .success)

            // Promote B while B's drain callback is mid-stall!
            router.route(to: b)
            router.waitForReconcileForTesting()

            // R4: While B's drain callback is still stalled, A MUST stay playing (no premature silence)!
            XCTAssertEqual(output.pullOnce(frames: 480, format: fmt), 1111, "Incumbent A must remain playing while B's drain stall clears")

            // Wait for B's 150 ms stall to finish naturally — NO further router calls!
            // `onRunExited` must automatically re-run `reconcile` and switch output to B!
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            var heardB = false
            while DispatchTime.now().uptimeNanoseconds < deadline {
                if output.pullOnce(frames: 480, format: fmt) == 2222 {
                    heardB = true
                    break
                }
                usleep(5_000)
            }
            XCTAssertTrue(heardB, "Sound must automatically switch to B once its 150 ms drain stall ends")
            XCTAssertFalse(b.isDrainRunning)
            // Wait briefly for A to move onto its drain timer.
            let aDrainDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
            while DispatchTime.now().uptimeNanoseconds < aDrainDeadline && !a.isDrainRunning {
                usleep(2_000)
            }
            XCTAssertTrue(a.isDrainRunning, "Replaced A must move to drain timer once B takes over")

            a.detach(); b.detach()
            output.emitStreamEvent(.willStop)
            router.waitForReclaimForTesting()
        }

        // Subcase B: Single adapter A is on drain timer with a 150 ms stall when output starts `.willStart`.
        // Sound must come back by itself once the 150 ms stall ends!
        do {
            let output = RealWaitingLoopbackOutput()
            let router = PlayoutRouter(output: output)
            let a = router.makeAdapter()
            let delA = FakeADMDelegate(); delA.device = a; delA.playoutFillSample = 3333

            let stallEntered = DispatchSemaphore(value: 0)
            let stallOnce = RTAtomicInt32(0)
            delA.onPlayoutPullFilled = {
                if stallOnce.compareExchange(expected: 0, desired: 1) {
                    stallEntered.signal()
                    usleep(150_000)
                }
            }

            XCTAssertTrue(a.initialize(with: delA)); XCTAssertTrue(a.initializePlayout()); XCTAssertTrue(a.startPlayout())
            XCTAssertEqual(stallEntered.wait(timeout: .now() + .seconds(2)), .success)

            router.route(to: a)
            output.emitStreamEvent(.willStart(timing, onDevice: true))
            router.waitForReconcileForTesting()

            // Wait for 150 ms stall to finish naturally — NO additional router calls!
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            var heardA = false
            while DispatchTime.now().uptimeNanoseconds < deadline {
                if output.pullOnce(frames: 480, format: fmt) == 3333 {
                    heardA = true
                    break
                }
                usleep(5_000)
            }
            XCTAssertTrue(heardA, "Single adapter A must automatically start playing on output after 150 ms drain stall")
            XCTAssertFalse(a.isDrainRunning)

            a.detach()
            output.emitStreamEvent(.willStop)
            router.waitForReclaimForTesting()
        }
    }

    // MARK: - Capture rebuild deterministic tests

    /// / R2: While `reclaimQueue` is actively waiting on slot 0's stalled callback,
    /// stream `.willStop` and `.willStart(44.1 kHz)` MUST complete immediately without blocking
    /// on slot 0 and MUST transition the healthy consumer on slot 1 cleanly.
    func testStreamStopAndRestartDuringActiveReclamationNeverBlocksHealthyConsumer() {
        let fmt48 = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmt44 = PCMFormat(sampleRate: 44_100, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt48, buffer: 0.01, latency: 0),
            initiallyActive: true
        )

        guard let stalledAdapter = fanOut.makeAdapter(),
              let healthyAdapter = fanOut.makeAdapter() else {
            XCTFail("Expected both capture slots")
            return
        }

        let delStalled = FakeADMDelegate(); delStalled.device = stalledAdapter
        let delHealthy = FakeADMDelegate(); delHealthy.device = healthyAdapter
        let cbEntered = DispatchSemaphore(value: 0)
        let cbRelease = DispatchSemaphore(value: 0)
        delStalled.onRecordedDataEntered = {
            cbEntered.signal()
            _ = cbRelease.wait(timeout: .now() + .seconds(5))
        }

        XCTAssertTrue(stalledAdapter.initialize(with: delStalled))
        XCTAssertTrue(stalledAdapter.initializeRecording())
        XCTAssertTrue(stalledAdapter.startRecording())
        stalledAdapter.setGate(true)

        XCTAssertTrue(healthyAdapter.initialize(with: delHealthy))
        XCTAssertTrue(healthyAdapter.initializeRecording())
        XCTAssertTrue(healthyAdapter.startRecording())
        healthyAdapter.setGate(true)

        // Start a stalled audio delivery on slot 0.
        let samples48 = [Int16](repeating: 444, count: 480)
        let audioDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            samples48.withUnsafeBufferPointer { buf in
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt48, hostTime: 1)
            }
            audioDone.signal()
        }
        XCTAssertEqual(cbEntered.wait(timeout: .now() + .seconds(2)), .success)

        // Retire slot 0 and PROVE `reclaimQueue` is actively running its wait loop BEFORE `.willStop`/`.willStart`.
        let reclaimStarted = DispatchSemaphore(value: 0)
        fanOut.testingHookOnReclaimWaitStart = { reclaimStarted.signal() }
        stalledAdapter.detach()
        XCTAssertEqual(reclaimStarted.wait(timeout: .now() + .seconds(2)), .success)
        fanOut.testingHookOnReclaimWaitStart = nil
        XCTAssertEqual(fanOut.retiredSlotCountForTesting, 1)
        XCTAssertEqual(fanOut.attachedConsumerCount, 1)

        // Now issue `.willStop` and `.willStart(44.1 kHz)` while slot 0 is STILL stalled and reclaiming!
        let t0 = DispatchTime.now().uptimeNanoseconds
        fanOut.handleStreamEvent(.willStop)
        fanOut.handleStreamEvent(.willStart(StreamTiming(fmt44, buffer: 256.0 / 44_100.0, latency: 0), onDevice: true))
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(elapsedMs, 100.0, "Stream stop/restart must NOT block on slot 0 reclamation (took \(elapsedMs) ms)")

        // Healthy consumer on slot 1 MUST deliver 44.1 kHz cleanly while slot 0 is STILL stalled!
        let beforeHealthy = delHealthy.deliveredCallbacks.load()
        let samples44 = [Int16](repeating: 555, count: 256)
        samples44.withUnsafeBufferPointer { buf in
            for _ in 0..<5 {
                fanOut.deliver(samples: buf.baseAddress!, frames: 256, format: fmt44, hostTime: 2)
            }
        }
        XCTAssertEqual(delHealthy.deliveredCallbacks.load() - beforeHealthy, 5, "Healthy slot 1 must deliver new 44.1 kHz frames")
        XCTAssertEqual(healthyAdapter.formatMismatchCallbacks, 0)

        // Even detaching and re-attaching slot 1 while slot 0 is STILL stalled must succeed (no HOL blocking)!
        healthyAdapter.detach()
        guard let replacement = fanOut.makeAdapter() else {
            XCTFail("Healthy slot 1 must be immediately reusable while slot 0 is still reclaiming")
            cbRelease.signal()
            return
        }
        replacement.detach()

        // Release slot 0's stalled callback -> background reclaimer finishes and frees slot 0.
        cbRelease.signal()
        XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
        fanOut.waitForReclaimForTesting()
        XCTAssertEqual(fanOut.retiredSlotCountForTesting, 0)
        XCTAssertEqual(stalledAdapter.gate.lifecycle, .reclaimed)
    }

    /// / R1: If a capture adapter's callback is stalled when `.willStart(44.1 kHz)` runs,
    /// format preparation MUST fail explicitly and retire the stalled adapter instead of committing
    /// and reopening it with the stale 48 kHz format.
    func testFailedCaptureFormatPrepRetiresAdapterAndNeverReopensStaleFormat() {
        let fmt48 = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmt44 = PCMFormat(sampleRate: 44_100, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt48, buffer: 0.01, latency: 0),
            initiallyActive: true
        )

        guard let adapter = fanOut.makeAdapter() else {
            XCTFail("Expected adapter")
            return
        }
        let del = FakeADMDelegate(); del.device = adapter
        let cbEntered = DispatchSemaphore(value: 0)
        let cbRelease = DispatchSemaphore(value: 0)
        let stallOnce = RTAtomicInt32(0)
        del.onRecordedDataEntered = {
            if stallOnce.compareExchange(expected: 0, desired: 1) {
                cbEntered.signal()
                _ = cbRelease.wait(timeout: .now() + .seconds(5))
            }
        }

        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializeRecording())
        XCTAssertTrue(adapter.startRecording())
        adapter.setGate(true)

        let samples48 = [Int16](repeating: 611, count: 480)
        let audioDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            samples48.withUnsafeBufferPointer { buf in
                fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt48, hostTime: 1)
            }
            audioDone.signal()
        }
        XCTAssertEqual(cbEntered.wait(timeout: .now() + .seconds(2)), .success)

        // Issue `.willStart(44.1 kHz)` while slot 0's 48 kHz callback is still stalled ->
        // MUST retire the adapter rather than reopening with stale 48 kHz format!
        fanOut.handleStreamEvent(.willStart(StreamTiming(fmt44, buffer: 256.0 / 44_100.0, latency: 0), onDevice: true))
        XCTAssertTrue(adapter.gate.isRetired, "Failed format prep must retire the stalled adapter")
        XCTAssertFalse(adapter.isGateOpen, "Retired adapter must never reopen")
        XCTAssertEqual(fanOut.attachedConsumerCount, 0)
        XCTAssertEqual(fanOut.retiredSlotCountForTesting, 1)

        // Release callback -> slot reclaims cleanly and zero 44.1 kHz format mismatches occur.
        cbRelease.signal()
        XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
        fanOut.waitForReclaimForTesting()
        XCTAssertEqual(fanOut.retiredSlotCountForTesting, 0)
        XCTAssertEqual(adapter.gate.lifecycle, .reclaimed)

        let samples44 = [Int16](repeating: 622, count: 256)
        samples44.withUnsafeBufferPointer { buf in
            fanOut.deliver(samples: buf.baseAddress!, frames: 256, format: fmt44, hostTime: 2)
        }
        XCTAssertEqual(adapter.formatMismatchCallbacks, 0, "Retired adapter must never process stale-format deliveries")
    }

    /// / R2: Standalone `CaptureDeviceAdapter.setGate(false)` revocation timeout MUST
    /// route through `CaptureFanOut`'s single retire operation so the slot returns to `.free` after
    /// the stalled callback exits without needing a separate `detach()`.
    func testStandaloneGateRevocationTimeoutRetiresAndReclaimsSlot() {
        let fmt48 = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt48, buffer: 0.01, latency: 0),
            initiallyActive: true
        )

        // Repeat twice to prove both slots would have been exhausted without 's fix!
        for round in 0..<3 {
            guard let adapter = fanOut.makeAdapter() else {
                XCTFail("Round \(round): fanOut slot exhausted after standalone revocation timeout!")
                return
            }
            let del = FakeADMDelegate(); del.device = adapter
            let cbEntered = DispatchSemaphore(value: 0)
            let cbRelease = DispatchSemaphore(value: 0)
            del.onRecordedDataEntered = {
                cbEntered.signal()
                _ = cbRelease.wait(timeout: .now() + .seconds(3))
            }

            XCTAssertTrue(adapter.initialize(with: del))
            XCTAssertTrue(adapter.initializeRecording())
            XCTAssertTrue(adapter.startRecording())
            adapter.setGate(true)

            let samples = [Int16](repeating: 711, count: 480)
            let audioDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                samples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmt48, hostTime: 1)
                }
                audioDone.signal()
            }
            XCTAssertEqual(cbEntered.wait(timeout: .now() + .seconds(2)), .success)

            // Standalone `setGate(false)` hits its 100 ms R2 bound -> MUST retire via `fanOut.retire`!
            // Notice we intentionally do NOT call `adapter.detach()`.
            adapter.setGate(false)
            XCTAssertTrue(adapter.gate.isRetired, "Round \(round): timed-out standalone gate must retire")
            XCTAssertEqual(adapter.gate.quiesceTimeoutCount, 1)
            XCTAssertEqual(fanOut.attachedConsumerCount, 0)
            XCTAssertEqual(fanOut.retiredSlotCountForTesting, 1)

            // Release stalled callback -> single reclaimer frees the slot with NO `detach()` call!
            cbRelease.signal()
            XCTAssertEqual(audioDone.wait(timeout: .now() + .seconds(2)), .success)
            fanOut.waitForReclaimForTesting()
            XCTAssertEqual(fanOut.retiredSlotCountForTesting, 0, "Round \(round): slot must return to .free")
            XCTAssertEqual(adapter.gate.lifecycle, .reclaimed)
        }

        // Confirm both preallocated slots are available.
        let a = fanOut.makeAdapter()
        let b = fanOut.makeAdapter()
        XCTAssertNotNil(a)
        XCTAssertNotNil(b)
        a?.detach()
        b?.detach()
        fanOut.waitForReclaimForTesting()
    }

    /// Director R1–R4 requirement: 200 reconnects with random capture and playout stalls, stream
    /// restarts, waiting-output route switches, and concurrent ADM terminations without exhausting
    /// capture slots or leaking playout/capture leases.
    func testTwoHundredReconnectsWithRandomStallsNeverExhaustSlots() {
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)
        let inTiming = StreamTiming(fmtIn, buffer: 0.01, latency: 0)
        let outTiming = StreamTiming(fmtOut, buffer: 0.01, latency: 0.005)

        let fanOut = CaptureFanOut(initialTiming: inTiming, initiallyActive: true)
        let output = RealWaitingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        output.emitStreamEvent(.willStart(outTiming, onDevice: true))

        var seed: UInt64 = 0x5EED_CAFE_200_1
        func nextRand(_ bound: UInt64) -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (seed >> 16) % bound
        }

        let inSamples = [Int16](repeating: 321, count: 480)
        let inFlightGroup = DispatchGroup()

        for i in 0..<200 {
            // Wait only if both capture slots are temporarily draining a previous short random stall.
            var maybeCap = fanOut.makeAdapter()
            if maybeCap == nil {
                fanOut.waitForReclaimForTesting()
                maybeCap = fanOut.makeAdapter()
            }
            guard let cap = maybeCap else {
                XCTFail("Capture slots exhausted at reconnect iteration \(i)")
                return
            }

            let capStallUs: UInt32 = (nextRand(4) == 0) ? UInt32(1_000 + nextRand(12_000)) : 0
            let playStallUs: UInt32 = (nextRand(4) == 0) ? UInt32(1_000 + nextRand(12_000)) : 0

            let delCap = FakeADMDelegate(); delCap.device = cap
            let capEntered = DispatchSemaphore(value: 0)
            let capOnce = RTAtomicInt32(0)
            if capStallUs > 0 {
                delCap.onRecordedDataEntered = {
                    if capOnce.compareExchange(expected: 0, desired: 1) {
                        capEntered.signal()
                        usleep(capStallUs)
                    }
                }
            }
            XCTAssertTrue(cap.initialize(with: delCap))
            XCTAssertTrue(cap.initializeRecording())
            XCTAssertTrue(cap.startRecording())
            cap.setGate(true)

            let play = router.makeAdapter()
            let delPlay = FakeADMDelegate(); delPlay.device = play; delPlay.playoutFillSample = Int16((i % 2000) + 1)
            let playEntered = DispatchSemaphore(value: 0)
            let playOnce = RTAtomicInt32(0)
            if playStallUs > 0 {
                delPlay.onPlayoutPullFilled = {
                    if playOnce.compareExchange(expected: 0, desired: 1) {
                        playEntered.signal()
                        usleep(playStallUs)
                    }
                }
            }
            XCTAssertTrue(play.initialize(with: delPlay))
            XCTAssertTrue(play.initializePlayout())
            XCTAssertTrue(play.startPlayout())
            router.route(to: play)

            // Drive a concurrent capture delivery and playout pull (some with random stalls!).
            inFlightGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                inSamples.withUnsafeBufferPointer { buf in
                    fanOut.deliver(samples: buf.baseAddress!, frames: 480, format: fmtIn, hostTime: UInt64(i + 1))
                }
                inFlightGroup.leave()
            }
            if capStallUs > 0 {
                _ = capEntered.wait(timeout: .now() + .milliseconds(200))
            }

            if playStallUs > 0 {
                router.waitForReconcileForTesting()
                inFlightGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = output.pullOnce(frames: 480, format: fmtOut)
                    inFlightGroup.leave()
                }
                _ = playEntered.wait(timeout: .now() + .milliseconds(200))
            }

            // Occasionally inject stream restarts right across retirement/reclamation!
            if i % 17 == 0 {
                fanOut.handleStreamEvent(.willStop)
                fanOut.handleStreamEvent(.willStart(inTiming, onDevice: true))
            }

            // Retire via mixed paths: `detach()` or ADM `terminateDevice()`.
            if nextRand(2) == 0 {
                cap.detach()
                _ = cap.terminateDevice()
            } else {
                _ = cap.terminateDevice()
                cap.detach()
            }

            if nextRand(2) == 0 {
                play.detach()
                _ = play.terminateDevice()
            } else {
                _ = play.terminateDevice()
                play.detach()
            }
        }

        XCTAssertEqual(inFlightGroup.wait(timeout: .now() + .seconds(10)), .success)
        fanOut.waitForReclaimForTesting()
        output.emitStreamEvent(.willStop)
        router.waitForReclaimForTesting()

        XCTAssertEqual(fanOut.attachedConsumerCount, 0)
        XCTAssertEqual(fanOut.retiredSlotCountForTesting, 0, "All capture slots must reclaim cleanly after 200 stalled reconnects")
        XCTAssertNil(router.routedAdapter)

        // Prove both capture slots are immediately available at the end.
        let finalA = fanOut.makeAdapter()
        let finalB = fanOut.makeAdapter()
        XCTAssertNotNil(finalA)
        XCTAssertNotNil(finalB)
        finalA?.detach()
        finalB?.detach()
        fanOut.waitForReclaimForTesting()
    }

    #if DEBUG
    func testFirstDebugMicDeliveryDoesNotInitializeOrAllocateOnAudioThread() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0),
            initiallyActive: true
        )
        guard let adapter = fanOut.makeAdapter() else {
            return XCTFail("Expected adapter")
        }
        defer {
            adapter.detach()
            _ = adapter.terminateDevice()
        }

        let del = FakeADMDelegate()
        del.device = adapter
        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializeRecording())
        XCTAssertTrue(adapter.startRecording())
        adapter.setGate(true)

        let samples = [Int16](repeating: 100, count: 480)
        let hostTime = mach_absolute_time()

        // Measure heap allocations on the VERY FIRST Debug microphone delivery (without any
        // prior read of `CaptureFanOut.debugLastDeliveredMicHostNs`).
        let allocs = samples.withUnsafeBufferPointer { buf -> Int64 in
            let ptr = buf.baseAddress!
            return countHeapAllocationsOnCurrentThread {
                fanOut.deliver(samples: ptr, frames: 480, format: fmt, hostTime: hostTime)
            }
        }

        XCTAssertEqual(del.deliveredCallbacks.load(), 1)
        XCTAssertEqual(
            allocs,
            0,
            "First Debug microphone delivery must perform ZERO heap allocations on the audio thread (got \(allocs))"
        )
        XCTAssertNotNil(CaptureFanOut.debugLastDeliveredMicHostNs)
    }

    func testStreamBackedFanOutFirstDebugSinkDeliveryDoesNotAllocateOnAudioThread() throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let stream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: stream, assumeStreamInitiallyActive: true)
        guard let adapter = fanOut.makeAdapter() else {
            return XCTFail("Expected adapter")
        }
        defer {
            adapter.detach()
            _ = adapter.terminateDevice()
        }

        let del = FakeADMDelegate()
        del.device = adapter
        XCTAssertTrue(adapter.initialize(with: del))
        XCTAssertTrue(adapter.initializeRecording())
        XCTAssertTrue(adapter.startRecording())
        adapter.setGate(true)
        fanOut.reconcileSinkSynchronously()

        let installedSink = try XCTUnwrap(stream.sink, "Expected capture sink installed on stream")
        let samples = [Int16](repeating: 200, count: 480)
        let hostTime = mach_absolute_time()

        let allocs = samples.withUnsafeBufferPointer { buf -> Int64 in
            let ptr = buf.baseAddress!
            return countHeapAllocationsOnCurrentThread {
                installedSink(ptr, 480, fmt, hostTime)
            }
        }

        XCTAssertEqual(del.deliveredCallbacks.load(), 1)
        XCTAssertEqual(
            allocs,
            0,
            "First Debug sink delivery on stream-backed CaptureFanOut must perform ZERO heap allocations (got \(allocs))"
        )
        XCTAssertNotNil(CaptureFanOut.debugLastDeliveredMicHostNs)
    }
    #endif
}
