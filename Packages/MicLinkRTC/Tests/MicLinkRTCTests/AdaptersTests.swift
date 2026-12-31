// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicLinkRT
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os
import XCTest
@testable import MicLinkRTC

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

/// Lock-free, allocation-free, Swift-ARC-free multi-thread Darwin malloc tracker backed strictly
/// by raw C atomics so `malloc_logger` never triggers Swift exclusivity checks or ARC inside malloc.
private struct MultiThreadAllocRawState {
    let active: CMicAtomicInt32Ref
    let captureStack: CMicAtomicInt32Ref
    let tid0: CMicAtomicUInt64Ref
    let tid1: CMicAtomicUInt64Ref
    let tid2: CMicAtomicUInt64Ref
    let tid3: CMicAtomicUInt64Ref
    let count0: CMicAtomicInt64Ref
    let count1: CMicAtomicInt64Ref
    let count2: CMicAtomicInt64Ref
    let count3: CMicAtomicInt64Ref
    let firstAllocType: CMicAtomicInt32Ref
    let firstAllocSize: CMicAtomicInt64Ref
    let firstAllocSlot: CMicAtomicInt32Ref
    let stackBuf: UnsafeMutablePointer<UnsafeMutableRawPointer?>
    let stackDepth: CMicAtomicInt32Ref
}

/// Immutable pointer to raw C atomics so `rtMultiThreadMallocLogger` NEVER calls `swift_beginAccess`
/// (which calls `SwiftTLSContext::get()` -> `malloc()` on fresh threads, causing infinite recursion!).
private nonisolated(unsafe) let rtMultiThreadAllocStatePtr: UnsafeMutablePointer<MultiThreadAllocRawState> = {
    let p = UnsafeMutablePointer<MultiThreadAllocRawState>.allocate(capacity: 1)
    p.initialize(to: MultiThreadAllocRawState(
        active: cmic_atomic_i32_create(0),
        captureStack: cmic_atomic_i32_create(0),
        tid0: cmic_atomic_u64_create(0),
        tid1: cmic_atomic_u64_create(0),
        tid2: cmic_atomic_u64_create(0),
        tid3: cmic_atomic_u64_create(0),
        count0: cmic_atomic_i64_create(0),
        count1: cmic_atomic_i64_create(0),
        count2: cmic_atomic_i64_create(0),
        count3: cmic_atomic_i64_create(0),
        firstAllocType: cmic_atomic_i32_create(0),
        firstAllocSize: cmic_atomic_i64_create(0),
        firstAllocSlot: cmic_atomic_i32_create(-1),
        stackBuf: UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 16),
        stackDepth: cmic_atomic_i32_create(0)
    ))
    return p
}()

private final class MultiThreadAllocTracker: @unchecked Sendable {
    static let shared = MultiThreadAllocTracker()
    private let rawPtr: UnsafeMutablePointer<MultiThreadAllocRawState>

    private init() {
        self.rawPtr = rtMultiThreadAllocStatePtr
    }

    func setActive(_ on: Bool) {
        cmic_atomic_i32_store(rawPtr.pointee.active, on ? 1 : 0)
    }

    func count(_ index: Int) -> Int64 {
        switch index {
        case 0: return cmic_atomic_i64_load(rawPtr.pointee.count0)
        case 1: return cmic_atomic_i64_load(rawPtr.pointee.count1)
        case 2: return cmic_atomic_i64_load(rawPtr.pointee.count2)
        default: return cmic_atomic_i64_load(rawPtr.pointee.count3)
        }
    }

    var firstSlot: Int32 { cmic_atomic_i32_load(rawPtr.pointee.firstAllocSlot) }
    var firstSize: Int64 { cmic_atomic_i64_load(rawPtr.pointee.firstAllocSize) }

    func reset(tids: (UInt64, UInt64, UInt64, UInt64), captureStack: Bool) {
        cmic_atomic_i32_store(rawPtr.pointee.active, 0)
        cmic_atomic_i32_store(rawPtr.pointee.captureStack, captureStack ? 1 : 0)
        cmic_atomic_u64_store(rawPtr.pointee.tid0, tids.0)
        cmic_atomic_u64_store(rawPtr.pointee.tid1, tids.1)
        cmic_atomic_u64_store(rawPtr.pointee.tid2, tids.2)
        cmic_atomic_u64_store(rawPtr.pointee.tid3, tids.3)
        cmic_atomic_i64_store(rawPtr.pointee.count0, 0)
        cmic_atomic_i64_store(rawPtr.pointee.count1, 0)
        cmic_atomic_i64_store(rawPtr.pointee.count2, 0)
        cmic_atomic_i64_store(rawPtr.pointee.count3, 0)
        cmic_atomic_i32_store(rawPtr.pointee.firstAllocType, 0)
        cmic_atomic_i64_store(rawPtr.pointee.firstAllocSize, 0)
        cmic_atomic_i32_store(rawPtr.pointee.firstAllocSlot, -1)
        cmic_atomic_i32_store(rawPtr.pointee.stackDepth, 0)
    }

    func dumpFirstStack() {
        let depth = Int(cmic_atomic_i32_load(rawPtr.pointee.stackDepth))
        guard depth > 0 else { return }
        if let syms = backtrace_symbols(rawPtr.pointee.stackBuf, Int32(depth)) {
            for i in 0..<depth {
                if let s = syms[i] { print("  WORKER_ALLOC[\(i)] \(String(cString: s))") }
            }
            free(syms)
        }
    }
}

private let rtMultiThreadMallocLogger: MallocLoggerFn = { type, _, arg2, _, _, _ in
    guard (type & 0x06) != 0 else { return }
    let p = rtMultiThreadAllocStatePtr
    guard cmic_atomic_i32_load(p.pointee.active) != 0 else { return }
    let tid = cmic_current_thread_id()
    guard tid != 0 else { return }
    var slot: Int32 = -1
    if tid == cmic_atomic_u64_load(p.pointee.tid0) { _ = cmic_atomic_i64_add_fetch(p.pointee.count0, 1); slot = 0 }
    else if tid == cmic_atomic_u64_load(p.pointee.tid1) { _ = cmic_atomic_i64_add_fetch(p.pointee.count1, 1); slot = 1 }
    else if tid == cmic_atomic_u64_load(p.pointee.tid2) { _ = cmic_atomic_i64_add_fetch(p.pointee.count2, 1); slot = 2 }
    else if tid == cmic_atomic_u64_load(p.pointee.tid3) { _ = cmic_atomic_i64_add_fetch(p.pointee.count3, 1); slot = 3 }
    if slot >= 0 && cmic_atomic_i32_cas(p.pointee.firstAllocSlot, -1, slot) {
        cmic_atomic_i32_store(p.pointee.firstAllocType, Int32(bitPattern: type))
        cmic_atomic_i64_store(p.pointee.firstAllocSize, Int64(arg2))
        if cmic_atomic_i32_load(p.pointee.captureStack) != 0 {
            let d = backtrace(p.pointee.stackBuf, 16)
            cmic_atomic_i32_store(p.pointee.stackDepth, d)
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
        if durationUs > maxDurationUs { maxDurationUs = durationUs }
        let ratio = deadlineUs > 0 ? (durationUs / deadlineUs) : Double.infinity
        if ratio > worstRatio {
            worstRatio = ratio
            worstDurationUs = durationUs
            worstDeadlineUs = deadlineUs
            worstFrames = frames
        }
        if durationUs > deadlineUs { overrunCount &+= 1 }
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

    func replaceSink(_ sink: CaptureSink?) {
        sinkLease.deactivateAndQuiesce()
        activeSink = sink
        lock.withLock { $0.replaceSinkCallCount += 1 }
        if sink != nil { sinkLease.activate() }
    }

    func start(_ settings: CaptureSettings) throws {
        lock.withLock { $0.startCallCount += 1; $0.state = .running }
        startSyntheticToneThread()
    }

    func apply(_ settings: CaptureSettings) {}
    func retryNow() {}

    func stop() {
        lock.withLock { $0.stopCallCount += 1; $0.state = .off }
        stopSyntheticToneThread()
    }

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
            _ = cmic_set_realtime_thread_policy(5, 1, 3, false, nil)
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

    var pullCallbacks: Int64 { pullCallbacksCounter.load() }
    var pulledFrames: Int64 { pulledFramesCounter.load() }
    var nonSilentCallbacks: Int64 { nonSilentCallbacksCounter.load() }
    var peakAbsSample: Int32 { peakAbsSampleCounter.load() }
    var firstNonSilentUptimeNs: UInt64 { UInt64(bitPattern: firstNonSilentUptimeNsCounter.load()) }

    func resetCounters() {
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
        if pull != nil { pullLease.activate() }
    }

    func setRunning(_ running: Bool, token: UInt64) {
        if running { startOutput(token: token) } else { stopOutput(token: token) }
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
            _ = cmic_set_realtime_thread_policy(5, 1, 3, false, nil)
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
                            if localPeak > cur { self.peakAbsSampleCounter.store(localPeak) }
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

/// Fake `LKRTCAudioDeviceDelegate` executing `dispatchSync`/`dispatchAsync` on a dedicated ADM queue
/// and tracking exact notification order, received samples, and real-time delivery counts.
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
        var recordedSamples: [Int16] = []
    }

    let deliveredCallbacks = RTAtomicInt64(0)
    let deliveredFrames = RTAtomicInt64(0)
    let playoutCallbacks = RTAtomicInt64(0)
    let playoutFrames = RTAtomicInt64(0)
    weak var device: (any LKRTCAudioDevice)?
    var recordEventsOnAudioThread: Bool = false
    var captureRecordedSamples: Bool = false
    var onPlayoutPullFilled: (@Sendable () -> Void)?
    var onRecordedDataEntered: (@Sendable () -> Void)?
    var onDispatchAsyncEntered: (@Sendable () -> Void)?

    override init() {
        super.init()
        admQueue.setSpecific(key: admQueueKey, value: 1)
    }

    var events: [String] { lock.withLock { $0.events } }
    var observedInputRates: [Double] { lock.withLock { $0.observedInputRates } }
    var observedOutputRates: [Double] { lock.withLock { $0.observedOutputRates } }
    var recordedSamples: [Int16] { lock.withLock { $0.recordedSamples } }

    func clearRecordedSamples() { lock.withLock { $0.recordedSamples.removeAll() } }

    var playoutFillSample: Int16 {
        get { Int16(truncatingIfNeeded: playoutFillAtomic.load()) }
        set { playoutFillAtomic.store(Int32(newValue)) }
    }

    func setPlayoutFillValue(_ value: Int16) {
        playoutFillAtomic.store(Int32(value))
        lock.withLock { $0.playoutFillValue = value }
    }

    var deliverRecordedData: LKRTCAudioDeviceDeliverRecordedDataBlock {
        if !recordEventsOnAudioThread && !captureRecordedSamples {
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
        let recEvents = recordEventsOnAudioThread
        let capSamples = captureRecordedSamples
        return { [weak self] _, _, _, frameCount, inputData, _, _ in
            hook?()
            guard let self else { return noErr }
            self.deliveredCallbacks.addAndFetch(1)
            self.deliveredFrames.addAndFetch(Int64(frameCount))
            if capSamples, let bl = inputData?.pointee, let raw = bl.mBuffers.mData {
                let n = Int(bl.mBuffers.mDataByteSize) / MemoryLayout<Int16>.size
                let ptr = raw.assumingMemoryBound(to: Int16.self)
                let slice = Array(UnsafeBufferPointer(start: ptr, count: n))
                self.lock.withLock { $0.recordedSamples.append(contentsOf: slice) }
            }
            if recEvents {
                self.lock.withLock { $0.events.append("deliver:\(frameCount)") }
            }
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

    func notifyAudioInputInterrupted() { lock.withLock { $0.events.append("inputInterrupted") } }
    func notifyAudioOutputInterrupted() { lock.withLock { $0.events.append("outputInterrupted") } }

    func dispatchAsync(_ block: @escaping () -> Void) {
        let box = RTUncheckedSendable(block)
        let enteredHook = onDispatchAsyncEntered
        admQueue.async {
            enteredHook?()
            box.value()
        }
    }

    func dispatchSync(_ block: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: admQueueKey) != nil {
            block()
        } else {
            admQueue.sync(execute: block)
        }
    }
}

/// Waiting output double that blocks `replacePull(nil)` until an in-flight pull exits (rtclink9 #7).
private final class WaitingLoopbackOutput: LoopbackOutput, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<(@Sendable (StreamEvent) -> Void)?>(initialState: nil)
    private let lease = RTQuiescableLease()
    private var activePull: PlayoutPull?
    let replacePullNilCalls = RTAtomicInt32(0)

    var levelDBFS: Float { -60 }
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
    var onState: (@Sendable (UInt64, OutputState) -> Void)?

    func replacePull(_ pull: PlayoutPull?) {
        if pull == nil { _ = replacePullNilCalls.addAndFetch(1) }
        lease.deactivateAndQuiesce()
        activePull = pull
        if pull != nil { lease.activate() }
    }

    func setRunning(_ running: Bool, token: UInt64) {}

    func invokeStalledPull(entered: DispatchSemaphore, release: DispatchSemaphore) {
        if lease.tryEnter() {
            entered.signal()
            _ = release.wait(timeout: .now() + .seconds(15))
            if let pull = activePull {
                var buf = [Int16](repeating: 0, count: 960)
                buf.withUnsafeMutableBufferPointer {
                    pull($0.baseAddress!, 480, PCMFormat(sampleRate: 48_000, channels: 2))
                }
            }
            lease.exit()
        }
    }
}

// MARK: - Audio Route Adapter Tests

final class AdaptersTests: XCTestCase {
    func testCaptureFanOutTwoGatedConsumersAndNeverTouchesCaptureUnit() {
        let stream = SyntheticCaptureStream()
        let fanOut = CaptureFanOut(stream: stream, assumeStreamInitiallyActive: true)
        XCTAssertEqual(stream.startCallCount, 0)
        XCTAssertEqual(stream.stopCallCount, 0)
        XCTAssertEqual(stream.replaceSinkCallCount, 1, "S2: permanent physical binding installed once")

        guard let a = fanOut.makeAdapter(), let b = fanOut.makeAdapter() else {
            XCTFail("Expected two adapters")
            return
        }
        XCTAssertNil(fanOut.makeAdapter(), "At most 2 consumers per CaptureFanOut")

        let admA = FakeADMDelegate(); admA.device = a
        let admB = FakeADMDelegate(); admB.device = b
        XCTAssertTrue(a.initialize(with: admA)); XCTAssertTrue(a.initializeRecording()); XCTAssertTrue(a.startRecording())
        XCTAssertTrue(b.initialize(with: admB)); XCTAssertTrue(b.initializeRecording()); XCTAssertTrue(b.startRecording())
        XCTAssertTrue(waitForCondition { a.isADMReady && b.isADMReady })

        // Both start gated closed (`externalGate = false` by default on standalone makeAdapter).
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let samples = [Int16](repeating: 2000, count: 480)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time()) }
        usleep(20_000)
        XCTAssertEqual(admA.deliveredCallbacks.load(), 0)
        XCTAssertEqual(admB.deliveredCallbacks.load(), 0)

        // Open A only -> A receives, B receives 0.
        XCTAssertTrue(a.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time()) }
        XCTAssertTrue(waitForCondition { admA.deliveredCallbacks.load() == 1 })
        usleep(15_000)
        XCTAssertEqual(admB.deliveredCallbacks.load(), 0)

        // Open B -> both receive!
        XCTAssertTrue(b.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time()) }
        XCTAssertTrue(waitForCondition { admA.deliveredCallbacks.load() == 2 && admB.deliveredCallbacks.load() == 1 })

        a.detach(); b.detach()
        XCTAssertEqual(stream.startCallCount, 0)
        XCTAssertEqual(stream.stopCallCount, 0)
        XCTAssertEqual(stream.replaceSinkCallCount, 1, "S2: binding stays installed for physical unit lifetime")
    }

    func testCaptureStreamEventNotifiesInterruptedThenParamsBeforeDelivery() {
        let fmt48 = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmt44 = PCMFormat(sampleRate: 44_100, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt48, buffer: 0.01, latency: 0), initiallyActive: false)
        guard let adapter = fanOut.makeAdapter() else { XCTFail("Expected adapter"); return }
        let adm = FakeADMDelegate(); adm.device = adapter; adm.recordEventsOnAudioThread = true
        XCTAssertTrue(adapter.initialize(with: adm))
        XCTAssertTrue(adapter.initializeRecording())
        XCTAssertTrue(adapter.startRecording())
        XCTAssertTrue(adapter.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))

        fanOut.handleStreamEvent(.willStart(StreamTiming(fmt44, buffer: 0.01, latency: 0), onDevice: true))
        XCTAssertTrue(waitForCondition { adapter.isADMReady && adm.events.contains("inputParamsChanged:44100") })

        let samples = [Int16](repeating: 123, count: 441)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 441, format: fmt44, hostTime: mach_absolute_time()) }
        XCTAssertTrue(waitForCondition { adm.deliveredCallbacks.load() >= 1 })

        let ev = adm.events
        guard let idxInt = ev.firstIndex(of: "inputInterrupted"),
              let idxParam = ev.firstIndex(of: "inputParamsChanged:44100"),
              let idxDel = ev.firstIndex(where: { $0.hasPrefix("deliver:") }) else {
            XCTFail("Missing expected events: \(ev)")
            return
        }
        XCTAssertLessThan(idxInt, idxParam, "notifyAudioInputInterrupted must precede notifyAudioInputParametersChange")
        XCTAssertLessThan(idxParam, idxDel, "ADM notifications must complete before any audio delivery")
        adapter.detach()
    }

    func testPlayoutRouterDrainDeviceHandoffRouteSwitchAndFailedRouteKeepsIncumbent() {
        let output = CountingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        guard let a = router.makeAdapter(), let b = router.makeAdapter() else { XCTFail("Expected 2 adapters"); return }
        XCTAssertNil(router.makeAdapter(), "At most 2 playout consumers")

        let admA = FakeADMDelegate(); admA.device = a; admA.setPlayoutFillValue(1111)
        let admB = FakeADMDelegate(); admB.device = b; admB.setPlayoutFillValue(2222)
        XCTAssertTrue(a.initialize(with: admA)); XCTAssertTrue(a.initializePlayout()); XCTAssertTrue(a.startPlayout())

        // B is NOT yet playing -> routing to B fails; routing to A succeeds!
        XCTAssertEqual(router.route(to: b), .failed)
        XCTAssertEqual(router.route(to: a), .switched)
        XCTAssertTrue(router.routedAdapter === a)

        // While output is stopped, A drains via worker 10 ms discard cadence.
        XCTAssertTrue(waitForCondition { a.drainTickCount >= 3 })

        // Start physical output -> A plays on device.
        output.startOutput(token: 1)
        XCTAssertTrue(waitForCondition { output.nonSilentCallbacks >= 5 })
        XCTAssertEqual(output.peakAbsSample, 1111)

        // Attempt failed route to unstarted B -> incumbent A MUST keep playing (Point 4)!
        XCTAssertEqual(router.route(to: b), .failed)
        XCTAssertTrue(router.routedAdapter === a)

        // Start B (drains while unrouted), then warm-switch A -> B -> output switches cleanly to 2222!
        XCTAssertTrue(b.initialize(with: admB)); XCTAssertTrue(b.initializePlayout()); XCTAssertTrue(b.startPlayout())
        XCTAssertTrue(waitForCondition { b.drainTickCount >= 2 })

        XCTAssertEqual(router.route(to: b), .switched)
        XCTAssertTrue(router.routedAdapter === b)
        output.resetCounters()
        XCTAssertTrue(waitForCondition { output.nonSilentCallbacks >= 5 && output.peakAbsSample == 2222 })

        // Clear route -> .cleared, output goes silent!
        XCTAssertEqual(router.route(to: nil), .cleared)
        XCTAssertNil(router.routedAdapter)
        // Wait for any in-flight pre-clear callback to finish updating counters before resetting.
        let pullsBeforeClear = output.pullCallbacks
        XCTAssertTrue(waitForCondition { output.pullCallbacks >= pullsBeforeClear + 2 })
        output.resetCounters()
        XCTAssertTrue(waitForCondition { output.pullCallbacks >= 4 })
        XCTAssertEqual(output.nonSilentCallbacks, 0)

        output.stopOutput(token: 1)
        a.detach(); b.detach()
    }

    func testVaryingFrameSizes128To512AndZeroRealTimeAllocations() {
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true)
        let router = PlayoutRouter()
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmtOut, buffer: 0.01, latency: 0), onDevice: true))

        guard let cap = fanOut.makeAdapter(), let play = router.makeAdapter() else { XCTFail(); return }
        let admC = FakeADMDelegate(); admC.device = cap
        let admP = FakeADMDelegate(); admP.device = play; admP.setPlayoutFillValue(777)
        XCTAssertTrue(cap.initialize(with: admC)); XCTAssertTrue(cap.initializeRecording()); XCTAssertTrue(cap.startRecording())
        XCTAssertTrue(waitForCondition { cap.isADMReady })
        XCTAssertTrue(cap.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        XCTAssertTrue(play.initialize(with: admP)); XCTAssertTrue(play.initializePlayout()); XCTAssertTrue(play.startPlayout())
        XCTAssertEqual(router.route(to: play), .switched)

        let sizes = [128, 192, 256, 320, 384, 480, 512]
        let inBuf = UnsafeMutablePointer<Int16>.allocate(capacity: 512)
        let outBuf = UnsafeMutablePointer<Int16>.allocate(capacity: 512 * 2)
        defer { inBuf.deallocate(); outBuf.deallocate() }
        for i in 0..<512 { inBuf[i] = 321 }

        // Warm up once before measuring zero RT heap allocations.
        fanOut.deliver(samples: inBuf, frames: 256, format: fmtIn, hostTime: mach_absolute_time())
        play.pullOnAudioThread(buffer: outBuf, frames: 256, format: fmtOut)

        let allocs = countHeapAllocationsOnCurrentThread {
            var iter = 0
            while iter < 140 {
                let n = sizes[iter % sizes.count]
                fanOut.deliver(samples: inBuf, frames: n, format: fmtIn, hostTime: mach_absolute_time())
                play.pullOnAudioThread(buffer: outBuf, frames: n, format: fmtOut)
                iter &+= 1
            }
        }
        XCTAssertEqual(allocs, 0, "Core Audio capture push & playout pop must perform ZERO heap allocations")
        // Wait for the burst backlog to drain before running the paced varying-size cycle check.
        XCTAssertTrue(waitForCondition { cmic_capture_ring_available(fanOut.worker.ring) < 480 })
        // Verify paced varying-size frames all decode cleanly on the RT worker without ring overrun.
        // Each 7-size cycle sums to 2,272 frames (>= 4 full 480-frame 10 ms WebRTC callbacks).
        let beforeDelivered = admC.deliveredCallbacks.load()
        for cycle in 0..<4 {
            let prev = admC.deliveredCallbacks.load()
            for n in sizes {
                fanOut.deliver(samples: inBuf, frames: n, format: fmtIn, hostTime: mach_absolute_time())
            }
            XCTAssertTrue(
                waitForCondition { cmic_capture_ring_available(fanOut.worker.ring) < 480 && admC.deliveredCallbacks.load() >= prev + 4 },
                "cycle \(cycle) did not deliver >= 4 10ms callbacks"
            )
        }
        XCTAssertGreaterThanOrEqual(admC.deliveredCallbacks.load(), beforeDelivered + 16)
        cap.detach(); play.detach()
    }

    func testCallbackDeadlineTrackerDetectsFrameDurationOverruns() {
        var tracker = CallbackDeadlineTracker(sampleRate: 48_000)
        tracker.record(durationUs: 500, frames: 256)
        XCTAssertEqual(tracker.overrunCount, 0)
        tracker.record(durationUs: 10_000, frames: 256)
        XCTAssertEqual(tracker.overrunCount, 1)
    }

    // MARK: - Tagged-sample zero-leakage proof (Review #1 & #3 — Capture AND Playout)

    func testTaggedSamplesCaptureThroughSwitchRevokeMuteStopRestartOverrunZeroWrongSamples() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)

        func pushTag(_ tag: Int16, frames: Int = 480, count: Int = 1) {
            let buf = [Int16](repeating: tag, count: frames)
            for _ in 0..<count {
                buf.withUnsafeBufferPointer {
                    fanOut.deliver(samples: $0.baseAddress!, frames: frames, format: fmt, hostTime: mach_absolute_time())
                }
            }
        }

        // Pre-authorization backlog (tag 1001) BEFORE any consumer is authorized -> MUST NEVER leak!
        pushTag(1001, frames: 480, count: 6)

        guard let peerA = fanOut.makeAdapter(), let peerB = fanOut.makeAdapter() else { XCTFail(); return }
        let admA = FakeADMDelegate(); admA.device = peerA; admA.captureRecordedSamples = true
        let admB = FakeADMDelegate(); admB.device = peerB; admB.captureRecordedSamples = true
        XCTAssertTrue(peerA.initialize(with: admA)); XCTAssertTrue(peerA.initializeRecording()); XCTAssertTrue(peerA.startRecording())
        XCTAssertTrue(peerB.initialize(with: admB)); XCTAssertTrue(peerB.initializeRecording()); XCTAssertTrue(peerB.startRecording())
        XCTAssertTrue(waitForCondition { peerA.isADMReady && peerB.isADMReady })

        // Period 1: Authorize peerA ONLY (tag 2001). Pre-open tag 1001 must NOT appear in peerA or peerB.
        pushTag(1002, frames: 480, count: 4)
        XCTAssertTrue(peerA.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        pushTag(2001, frames: 480, count: 3)
        XCTAssertTrue(waitForCondition { admA.recordedSamples.count >= 480 * 3 })
        XCTAssertTrue(admA.recordedSamples.allSatisfy { $0 == 2001 }, "Peer A period 1 got wrong sample: \(Set(admA.recordedSamples))")
        XCTAssertEqual(admB.recordedSamples.count, 0, "Peer B (closed) must receive 0 samples")

        // Mute peerA (`setExternalGateSync(false)`): tag 3001 during mute MUST NOT reach A or B!
        XCTAssertTrue(peerA.setExternalGateSync(false, nowNs: cmic_monotonic_now_ns()))
        admA.clearRecordedSamples()
        pushTag(3001, frames: 480, count: 5)
        usleep(30_000)
        XCTAssertEqual(admA.recordedSamples.count, 0, "Muted peerA received samples: \(Set(admA.recordedSamples))")

        // Stream stop & restart + overrun while muted: pre-restart tag 3002 MUST NOT leak when A reopens!
        fanOut.handleStreamEvent(.willStop)
        pushTag(3002, frames: 480, count: 3)
        fanOut.handleStreamEvent(.willStart(StreamTiming(fmt, buffer: 0.01, latency: 0), onDevice: true))
        XCTAssertTrue(waitForCondition { peerA.isADMReady && peerB.isADMReady && peerA.notificationCounts.parametersChanged >= 1 && peerB.notificationCounts.parametersChanged >= 1 })

        // Reopen peerA AND open peerB simultaneously (Period 2 -> tag 4001), forcing an overrun first with tag 3003!
        pushTag(3003, frames: 480, count: 40) // > ring capacity while closed -> discarded cleanly
        XCTAssertTrue(peerA.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        XCTAssertTrue(peerB.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        pushTag(4001, frames: 480, count: 3)
        XCTAssertTrue(waitForCondition { admA.recordedSamples.count >= 480 * 3 && admB.recordedSamples.count >= 480 * 3 })
        XCTAssertTrue(admA.recordedSamples.allSatisfy { $0 == 4001 }, "Peer A period 2 got wrong sample: \(Set(admA.recordedSamples))")
        XCTAssertTrue(admB.recordedSamples.allSatisfy { $0 == 4001 }, "Peer B period 2 got wrong sample: \(Set(admB.recordedSamples))")

        // Revoke peerA permanently; tag 5001 must reach ONLY peerB, never peerA!
        peerA.detach()
        admA.clearRecordedSamples(); admB.clearRecordedSamples()
        pushTag(5001, frames: 480, count: 3)
        XCTAssertTrue(waitForCondition { admB.recordedSamples.count >= 480 * 3 })
        usleep(20_000)
        XCTAssertEqual(admA.recordedSamples.count, 0, "Revoked peerA received samples")
        XCTAssertTrue(admB.recordedSamples.allSatisfy { $0 == 5001 }, "Peer B post-A-revoke got wrong sample: \(Set(admB.recordedSamples))")

        peerB.detach()
    }

    func testTaggedSamplesPlayoutThroughSwitchRevokeMuteStopRestartZeroWrongSamples() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 2)
        let router = PlayoutRouter()
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmt, buffer: 0.01, latency: 0), onDevice: true))

        guard let peerA = router.makeAdapter(), let peerB = router.makeAdapter() else { XCTFail(); return }
        let admA = FakeADMDelegate(); admA.device = peerA; admA.setPlayoutFillValue(1111)
        let admB = FakeADMDelegate(); admB.device = peerB; admB.setPlayoutFillValue(2222)
        XCTAssertTrue(peerA.initialize(with: admA)); XCTAssertTrue(peerA.initializePlayout()); XCTAssertTrue(peerA.startPlayout())
        XCTAssertTrue(peerB.initialize(with: admB)); XCTAssertTrue(peerB.initializePlayout()); XCTAssertTrue(peerB.startPlayout())

        let frames = 256
        let count = frames * fmt.channels
        var buf = [Int16](repeating: 0, count: count)

        func pull(_ adapter: PlayoutDeviceAdapter) -> Set<Int16> {
            buf.withUnsafeMutableBufferPointer {
                adapter.pullOnAudioThread(buffer: $0.baseAddress!, frames: frames, format: fmt)
            }
            return Set(buf)
        }

        // Route to A -> ONLY 1111 (or 0), NEVER 2222!
        XCTAssertEqual(router.route(to: peerA), .switched)
        XCTAssertEqual(pull(peerA), [1111])
        XCTAssertEqual(pull(peerB), [0], "Unrouted peerB must pull zeroes")

        // Switch A -> B: ring flushed BEFORE reply -> next pull has ONLY 2222, NEVER 1111!
        XCTAssertEqual(router.route(to: peerB), .switched)
        for _ in 0..<4 {
            let s = pull(peerB)
            XCTAssertFalse(s.contains(1111), "Stale peerA sample 1111 leaked after switch to B: \(s)")
            XCTAssertTrue(s.isSubset(of: [0, 2222]), "Unexpected sample after switch to B: \(s)")
        }

        // Mute peerB (`setExternalGateSync(false)`): immediately zeroes, NEVER 2222!
        XCTAssertTrue(peerB.setExternalGateSync(false, nowNs: cmic_monotonic_now_ns()))
        XCTAssertEqual(pull(peerB), [0], "Muted peerB must immediately output zeroes")

        // Change peerB's waveform to Period 2 (tag 3333), reopen -> ONLY 3333, NEVER old 2222!
        admB.setPlayoutFillValue(3333)
        XCTAssertTrue(peerB.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        XCTAssertEqual(pull(peerB), [3333], "Reopened peerB must play new period 3333 with zero old 2222")

        // Stop & restart output -> change to tag 4444 -> ONLY 4444!
        router.handleOutputStreamEvent(.willStop)
        XCTAssertEqual(pull(peerB), [0], "Stopped output must silence ring")
        admB.setPlayoutFillValue(4444)
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmt, buffer: 0.01, latency: 0), onDevice: true))
        XCTAssertEqual(pull(peerB), [4444])

        // Permanent revoke (`detach`) -> immediately zeroes!
        peerB.detach()
        XCTAssertEqual(pull(peerB), [0], "Revoked peerB must output zeroes immediately")
        peerA.detach()
    }

    // MARK: - rtclink9 Rapid stopPlayout -> startPlayout never permanently silences routed receiver

    func testRtclink9Finding1RapidPlayoutStopAndRestartRestoresAudio() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 2)
        let router = PlayoutRouter()
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmt, buffer: 0.01, latency: 0), onDevice: true))
        guard let adapter = router.makeAdapter() else { XCTFail(); return }
        let adm = FakeADMDelegate(); adm.device = adapter; adm.setPlayoutFillValue(5555)
        XCTAssertTrue(adapter.initialize(with: adm)); XCTAssertTrue(adapter.initializePlayout()); XCTAssertTrue(adapter.startPlayout())
        XCTAssertEqual(router.route(to: adapter), .switched)

        var buf = [Int16](repeating: 0, count: 256 * 2)
        for iter in 0..<25 {
            XCTAssertTrue(adapter.stopPlayout(), "iter \(iter)")
            XCTAssertTrue(adapter.initializePlayout(), "iter \(iter)")
            XCTAssertTrue(adapter.startPlayout(), "iter \(iter)")
            buf.withUnsafeMutableBufferPointer {
                adapter.pullOnAudioThread(buffer: $0.baseAddress!, frames: 256, format: fmt)
            }
            XCTAssertEqual(buf[0], 5555, "iter \(iter): audio must return immediately after rapid stop->start")
        }
        adapter.detach()
    }

    // MARK: - rtclink9 Dropping last PlayoutRouter reference with stalled waiting output NEVER blocks

    func testRtclink9Finding7RouterDeinitNeverBlocksOnStalledWaitingOutput() {
        let waitingOut = WaitingLoopbackOutput()
        let pullEntered = DispatchSemaphore(value: 0)
        let pullRelease = DispatchSemaphore(value: 0)

        var router: PlayoutRouter? = PlayoutRouter(output: waitingOut)
        XCTAssertNotNil(router)
        let pullDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            waitingOut.invokeStalledPull(entered: pullEntered, release: pullRelease)
            pullDone.signal()
        }
        XCTAssertEqual(pullEntered.wait(timeout: .now() + .seconds(15)), .success)

        // Drop the LAST strong reference to PlayoutRouter while output reader is stalled!
        // Non-blocking deinit is structurally proven because pullRelease stays held for 15 s;
        // upper bound stays 200 ms locally and widens to 2_000 ms under SKYMIC_SLOW_MACHINE=1 for thread pauses.
        let t0 = DispatchTime.now().uptimeNanoseconds
        router = nil
        let deinitMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        let maxDeinitMs = isSlowMachine ? 2_000.0 : 200.0
        XCTAssertLessThan(deinitMs, maxDeinitMs, "PlayoutRouter.deinit must NEVER block on stalled output reader (took \(deinitMs) ms, limit \(maxDeinitMs) ms)")

        // Release stalled reader -> async cleanup calls replacePull(nil) exactly ONCE!
        pullRelease.signal()
        XCTAssertEqual(pullDone.wait(timeout: .now() + .seconds(15)), .success)
        XCTAssertTrue(waitForCondition { waitingOut.replacePullNilCalls.load() == 1 })
        XCTAssertEqual(waitingOut.replacePullNilCalls.load(), 1, "Each physical installation must be removed once")
    }

    // MARK: - rtclink9 Genuine contested ADM queue termination without deadlock

    func testRtclink9Finding10ContestedADMQueueTerminationAndFormatChangeNeverDeadlocks() {
        let fmt48 = PCMFormat(sampleRate: 48_000, channels: 2)
        let fmt44 = PCMFormat(sampleRate: 44_100, channels: 2)
        let router = PlayoutRouter()
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmt48, buffer: 0.01, latency: 0), onDevice: true))
        guard let a = router.makeAdapter() else { XCTFail(); return }
        let admA = FakeADMDelegate(); admA.device = a; admA.setPlayoutFillValue(999)
        XCTAssertTrue(a.initialize(with: admA)); XCTAssertTrue(a.initializePlayout()); XCTAssertTrue(a.startPlayout())
        XCTAssertEqual(router.route(to: a), .switched)

        // Hold A's ADM queue, initiate output format change requiring ADM notification to A,
        // wait until dispatch onto A's ADM queue is queued, then invoke A.terminateDevice() BEFORE releasing A's ADM queue!
        let admBlocked = DispatchSemaphore(value: 0)
        let releaseADM = DispatchSemaphore(value: 0)
        admA.admQueue.async {
            admBlocked.signal()
            _ = releaseADM.wait(timeout: .now() + .seconds(15))
        }
        XCTAssertEqual(admBlocked.wait(timeout: .now() + .seconds(15)), .success)

        let formatDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            router.handleOutputStreamEvent(.willStart(StreamTiming(fmt44, buffer: 0.01, latency: 0), onDevice: true))
            formatDone.signal()
        }
        // Format change must NOT block waiting for A's blocked ADM queue (S1/Point 6 async ADM notify)!
        XCTAssertEqual(formatDone.wait(timeout: .now() + .seconds(15)), .success)

        // Terminate A while A's ADM queue is STILL blocked!
        let termDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertTrue(a.terminateDevice())
            termDone.signal()
        }
        XCTAssertEqual(termDone.wait(timeout: .now() + .seconds(15)), .success, "terminateDevice must complete boundedly without waiting for blocked ADM queue")

        releaseADM.signal()
    }

    // MARK: - Scheduling refusal fallback & delayed start return

    func testSchedulingRefusalFallsBackAndCounts() {
        var pol = RouteTimingPolicy.production
        pol.simulateRTSchedulingRefusal = true
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.01, latency: 0),
            initiallyActive: true,
            timingPolicy: pol
        )
        let router = PlayoutRouter(output: nil, cacheLifetimeNs: CaptureRouteMachine.defaultCacheLifetimeNs, timingPolicy: pol)
        XCTAssertTrue(waitForCondition { fanOut.rtSchedulingRefusalCount == 1 && router.rtSchedulingRefusalCount == 1 })
        XCTAssertEqual(fanOut.rtSchedulingGrantedCount, 0)
        XCTAssertEqual(router.rtSchedulingGrantedCount, 0)

        // Confirm audio still works normally on high-priority fallback!
        guard let cap = fanOut.makeAdapter() else { XCTFail(); return }
        let adm = FakeADMDelegate(); adm.device = cap
        XCTAssertTrue(cap.initialize(with: adm)); XCTAssertTrue(cap.initializeRecording()); XCTAssertTrue(cap.startRecording())
        XCTAssertTrue(waitForCondition { cap.isADMReady })
        XCTAssertTrue(cap.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        let samples = [Int16](repeating: 42, count: 480)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: PCMFormat(sampleRate: 48_000, channels: 1), hostTime: mach_absolute_time()) }
        XCTAssertTrue(waitForCondition { adm.deliveredCallbacks.load() == 1 })
        cap.detach()
    }

    func testDelayedStartRecordingAndStartPlayoutReturn() {
        // Worker may begin frame callbacks immediately after processing startRecording/startPlayout,
        // even if caller's startRecording()/startPlayout() return is slightly delayed — verify clean delivery/pull!
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true)
        let router = PlayoutRouter()
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmtOut, buffer: 0.01, latency: 0), onDevice: true))

        guard let cap = fanOut.makeAdapter(), let play = router.makeAdapter() else { XCTFail(); return }
        let admC = FakeADMDelegate(); admC.device = cap
        let admP = FakeADMDelegate(); admP.device = play; admP.setPlayoutFillValue(3210)
        XCTAssertTrue(cap.initialize(with: admC)); XCTAssertTrue(cap.initializeRecording())
        XCTAssertTrue(cap.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        XCTAssertTrue(cap.startRecording())
        XCTAssertTrue(waitForCondition { cap.isADMReady })
        let samples = [Int16](repeating: 123, count: 480)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmtIn, hostTime: mach_absolute_time()) }
        XCTAssertTrue(waitForCondition { admC.deliveredCallbacks.load() >= 1 })

        XCTAssertTrue(play.initialize(with: admP)); XCTAssertTrue(play.initializePlayout()); XCTAssertTrue(play.startPlayout())
        XCTAssertEqual(router.route(to: play), .switched)
        var out = [Int16](repeating: 0, count: 256 * 2)
        out.withUnsafeMutableBufferPointer { play.pullOnAudioThread(buffer: $0.baseAddress!, frames: 256, format: fmtOut) }
        XCTAssertEqual(out[0], 3210)

        cap.detach(); play.detach()
    }

    // MARK: - rtclink9 200 reconnects with zero masked allocation failures

    func testAdapterTeardown200TimesUnderConcurrentLoad() {
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true)
        let output = CountingLoopbackOutput()
        let router = PlayoutRouter(output: output)
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        fanOut.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 10_000_000_000 }
        router.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 10_000_000_000 }
        output.startOutput(token: 1)
        defer { output.stopOutput(token: 1) }

        let stopFeed = RTAtomicInt32(0)
        let feedDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let samples = [Int16](repeating: 777, count: 480)
            while stopFeed.load() == 0 {
                samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmtIn, hostTime: mach_absolute_time()) }
                usleep(2_000)
            }
            feedDone.signal()
        }
        defer { stopFeed.store(1); _ = feedDone.wait(timeout: .now() + .seconds(15)) }

        var firstAttemptAllocFailures = 0
        for iter in 0..<200 {
            guard let cap = fanOut.makeAdapter(), let play = router.makeAdapter() else {
                firstAttemptAllocFailures += 1
                continue
            }
            let admC = FakeADMDelegate(); admC.device = cap
            let admP = FakeADMDelegate(); admP.device = play; admP.setPlayoutFillValue(Int16((iter % 100) + 1))
            XCTAssertTrue(cap.initialize(with: admC)); XCTAssertTrue(cap.initializeRecording()); XCTAssertTrue(cap.startRecording())
            XCTAssertTrue(cap.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
            XCTAssertTrue(play.initialize(with: admP)); XCTAssertTrue(play.initializePlayout()); XCTAssertTrue(play.startPlayout())
            XCTAssertEqual(router.route(to: play), .switched)
            cap.detach()
            play.detach()
        }
        XCTAssertEqual(firstAttemptAllocFailures, 0, "rtclink9 #11: ZERO first-attempt allocation failures allowed across 200 reconnects")
        XCTAssertEqual(fanOut.attachedConsumerCount, 0)
        XCTAssertNil(router.routedAdapter)
    }

    // MARK: - ADM Timeout (Point 6): blocked ADM queue retires consumer & notifies link unavailable

    func testADMNotificationTimeoutRetiresConsumerAndNotifiesLinkUnavailable() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0),
            initiallyActive: true,
            admWaitTicks: 2,
            admProbeTicks: 2
        )
        guard let cap = fanOut.makeAdapter() else { XCTFail(); return }
        let unavailCalled = DispatchSemaphore(value: 0)
        cap.configureLinkAuthorization(requiresVerification: false, externalGate: true, cacheLifetimeNs: 60_000_000) {
            unavailCalled.signal()
        }
        let adm = FakeADMDelegate(); adm.device = cap
        XCTAssertTrue(cap.initialize(with: adm))
        XCTAssertTrue(cap.initializeRecording())

        // Block ADM queue so startRecording's format notification never completes!
        let admBlocked = DispatchSemaphore(value: 0)
        let admRelease = DispatchSemaphore(value: 0)
        adm.admQueue.async {
            admBlocked.signal()
            _ = admRelease.wait(timeout: .now() + .seconds(15))
        }
        XCTAssertEqual(admBlocked.wait(timeout: .now() + .seconds(15)), .success)
        defer { admRelease.signal() }

        XCTAssertTrue(cap.startRecording())
        // 2 + 2 = 4 process-run ticks (~200 ms) -> worker retires consumer and fires onWorkerUnavailable!
        XCTAssertEqual(unavailCalled.wait(timeout: .now() + .seconds(15)), .success, "Blocked ADM notification must retire consumer and notify link unavailable")
        XCTAssertEqual(fanOut.attachedConsumerCount, 0)
    }

    // MARK: - rtclink9 Old consumer retirement never deactivates newly allocated consumer

    func testRtclink9Finding2RetireOldConsumerNeverAffectsReplacement() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        guard let old = fanOut.makeAdapter(), let peerB = fanOut.makeAdapter() else { XCTFail(); return }
        old.detach()
        guard let replacement = fanOut.makeAdapter() else { XCTFail("Expected replacement after old retired"); return }
        let admR = FakeADMDelegate(); admR.device = replacement
        XCTAssertTrue(replacement.initialize(with: admR)); XCTAssertTrue(replacement.initializeRecording()); XCTAssertTrue(replacement.startRecording())
        XCTAssertTrue(waitForCondition { replacement.isADMReady })
        XCTAssertTrue(replacement.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))

        // Redundant/late retirement calls on the old adapter MUST NOT disturb replacement!
        old.detach()
        _ = old.terminateDevice()

        let samples = [Int16](repeating: 321, count: 480)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time()) }
        XCTAssertTrue(waitForCondition { admR.deliveredCallbacks.load() == 1 })
        replacement.detach(); peerB.detach()
    }

    // MARK: - rtclink9 Sender close never blocks on stalled capture stream reader

    func testRtclink9Finding3SenderCloseNeverBlocksOnStalledCaptureReader() throws {
        final class WaitingCaptureStream: AudioCaptureStream, @unchecked Sendable {
            private let lease = RTQuiescableLease()
            private var activeSink: CaptureSink?
            var format: PCMFormat { PCMFormat(sampleRate: 48_000, channels: 1) }
            var timing: StreamTiming { StreamTiming(format, buffer: 0.01, latency: 0) }
            var state: CaptureState { .running }
            var onState: (@MainActor (CaptureState) -> Void)?
            var onFormatChange: (@Sendable (PCMFormat) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            var sink: CaptureSink? { get { activeSink } set { replaceSink(newValue) } }
            var muted: Bool = false
            var levelDBFS: Float { -20 }
            var categoryGuardCount: Int { 0 }
            let replaceSinkNilCount = RTAtomicInt32(0)
            func replaceSink(_ sink: CaptureSink?) {
                if sink == nil { _ = replaceSinkNilCount.addAndFetch(1) }
                lease.deactivateAndQuiesce()
                activeSink = sink
                if sink != nil { lease.activate() }
            }
            func start(_ settings: CaptureSettings) throws {}
            func apply(_ settings: CaptureSettings) {}
            func retryNow() {}
            func stop() {}
            func invokeStalledCallback(entered: DispatchSemaphore, release: DispatchSemaphore) {
                if lease.tryEnter() {
                    entered.signal()
                    _ = release.wait(timeout: .now() + .seconds(15))
                    if let s = activeSink {
                        let buf = [Int16](repeating: 10, count: 480)
                        buf.withUnsafeBufferPointer { s($0.baseAddress!, 480, format, 1) }
                    }
                    lease.exit()
                }
            }
        }

        let stream = WaitingCaptureStream()
        var fanOut: CaptureFanOut? = CaptureFanOut(stream: stream, assumeStreamInitiallyActive: true)
        let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.20.1", index: 11)
        let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: boundary, fanOut: fanOut!)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cbDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            stream.invokeStalledCallback(entered: entered, release: release)
            cbDone.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + .seconds(15)), .success)

        // Both sender.close() AND dropping fanOut must return immediately without waiting for the stalled capture reader!
        // Structurally non-blocking because `release` stays held for 15 s; widened under SKYMIC_SLOW_MACHINE=1 for thread pauses.
        let t0 = DispatchTime.now().uptimeNanoseconds
        sender.close()
        fanOut = nil
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        let maxElapsedMs = isSlowMachine ? 8_000.0 : 200.0
        XCTAssertLessThan(elapsedMs, maxElapsedMs, "rtclink9 #3: sender close + fanOut deinit must never block on stalled capture reader (took \(elapsedMs) ms, limit \(maxElapsedMs) ms)")

        release.signal()
        XCTAssertEqual(cbDone.wait(timeout: .now() + .seconds(15)), .success)
        XCTAssertTrue(waitForCondition { stream.replaceSinkNilCount.load() == 1 })
    }

    // MARK: - rtclink9 ADM format-notification timeout closes owning RTCLink sender (.unavailable)

    func testRtclink9Finding4ADMTimeoutClosesOwningRTCLinkSender() throws {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(
            initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0),
            initiallyActive: true,
            admWaitTicks: 2,
            admProbeTicks: 2
        )
        let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.20.1", index: 11)
        let sender = try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: boundary, fanOut: fanOut)
        defer { sender.close() }
        let closedReasons = OSAllocatedUnfairLock<[SignalFailure]>(initialState: [])
        sender.onEvent = { ev in
            if case .closed(let r) = ev { closedReasons.withLock { $0.append(r) } }
        }
        guard let cap = sender.captureAdapter else { XCTFail(); return }
        let adm = FakeADMDelegate(); adm.device = cap
        XCTAssertTrue(cap.initialize(with: adm)); XCTAssertTrue(cap.initializeRecording())

        let admBlocked = DispatchSemaphore(value: 0)
        let admRelease = DispatchSemaphore(value: 0)
        adm.admQueue.async {
            admBlocked.signal()
            _ = admRelease.wait(timeout: .now() + .seconds(15))
        }
        XCTAssertEqual(admBlocked.wait(timeout: .now() + .seconds(15)), .success)
        defer { admRelease.signal() }

        XCTAssertTrue(cap.startRecording())
        XCTAssertTrue(waitForCondition(timeoutSeconds: 15.0) { sender.isClosed }, "rtclink9 #4: ADM timeout must close owning RTCLink sender")
        XCTAssertEqual(closedReasons.withLock { $0 }, [.unavailable])
        XCTAssertEqual(fanOut.attachedConsumerCount, 0)
    }

    // MARK: - Physical callbacks mid-execution survive destruction & output swap (zero UAF)

    func testCallbackMidExecutionSurvivesDestructionAndOutputSwap() {
        final class StallingCaptureStream: AudioCaptureStream, @unchecked Sendable {
            private let lock = NSLock()
            private var activeSink: CaptureSink?
            var format: PCMFormat { PCMFormat(sampleRate: 48_000, channels: 1) }
            var timing: StreamTiming { StreamTiming(format, buffer: 0.01, latency: 0) }
            var state: CaptureState { .running }
            var onState: (@MainActor (CaptureState) -> Void)?
            var onFormatChange: (@Sendable (PCMFormat) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            var sink: CaptureSink? { get { lock.withLock { activeSink } } set { replaceSink(newValue) } }
            var muted = false
            var levelDBFS: Float { -20 }
            var categoryGuardCount: Int { 0 }
            func replaceSink(_ sink: CaptureSink?) { lock.withLock { activeSink = sink } }
            func start(_ settings: CaptureSettings) throws {}
            func apply(_ settings: CaptureSettings) {}
            func retryNow() {}
            func stop() {}
            func copySink() -> CaptureSink? { lock.withLock { activeSink } }
        }

        final class StallingOutput: LoopbackOutput, @unchecked Sendable {
            private let lock = NSLock()
            private var activePull: PlayoutPull?
            var levelDBFS: Float { -120 }
            var onState: (@Sendable (UInt64, OutputState) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            func replacePull(_ pull: PlayoutPull?) { lock.withLock { activePull = pull } }
            func setRunning(_ running: Bool, token: UInt64) {}
            func copyPull() -> PlayoutPull? { lock.withLock { activePull } }
        }

        // 1. Capture callback captured BEFORE CaptureFanOut destruction, invoked AFTER deinit + delay -> zero UAF!
        let capStream = StallingCaptureStream()
        var fanOut: CaptureFanOut? = CaptureFanOut(stream: capStream, assumeStreamInitiallyActive: true)
        guard let heldSink = capStream.copySink() else { return XCTFail("Expected installed sink") }
        let capSamples = [Int16](repeating: 42, count: 256)
        fanOut = nil
        usleep(60_000) // Allow releaseQueue teardown & worker join to run while `heldSink` is still mid-flight!
        capSamples.withUnsafeBufferPointer { heldSink($0.baseAddress!, 256, capStream.format, 1234) }

        // 2. Playout callback captured BEFORE setOutput(other) AND BEFORE PlayoutRouter destruction -> zero UAF!
        let outA = StallingOutput(), outB = StallingOutput()
        var router: PlayoutRouter? = PlayoutRouter(output: outA)
        guard let heldPullA = outA.copyPull() else { return XCTFail("Expected installed pull on outA") }
        router?.setOutput(outB)
        guard let heldPullB = outB.copyPull() else { return XCTFail("Expected installed pull on outB") }
        router = nil
        usleep(60_000)
        var playBuf = [Int16](repeating: 99, count: 256 * 2)
        playBuf.withUnsafeMutableBufferPointer { heldPullA($0.baseAddress!, 256, PlayoutRouteMachine.defaultClientFormat) }
        XCTAssertTrue(playBuf.allSatisfy { $0 == 0 }, "Deactivated pull must safely output zeroes without UAF")
        playBuf = [Int16](repeating: 99, count: 256 * 2)
        playBuf.withUnsafeMutableBufferPointer { heldPullB($0.baseAddress!, 256, PlayoutRouteMachine.defaultClientFormat) }
        XCTAssertTrue(playBuf.allSatisfy { $0 == 0 })
    }

    // MARK: - Superseded / racing gate closes never leave playout permanently silent

    func testSupersededGateCloseNeverLeavesPlayoutPermanentlySilent() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 2)
        let router = PlayoutRouter()
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmt, buffer: 0.01, latency: 0), onDevice: true))
        guard let adapter = router.makeAdapter() else { return XCTFail() }
        let adm = FakeADMDelegate(); adm.device = adapter; adm.setPlayoutFillValue(4321)
        XCTAssertTrue(adapter.initialize(with: adm)); XCTAssertTrue(adapter.initializePlayout()); XCTAssertTrue(adapter.startPlayout())
        XCTAssertEqual(router.route(to: adapter), .switched)

        // 1. Direct deterministic out-of-order gate close/open reproduction:
        //    External close bumps suspendSeq & suspends ring; newer open (seq+2) reaches worker first;
        //    older close (seq+1) arrives second -> worker idempotently restores active route and sound flows!
        let baseSeq = adapter.handle.gateSeq.load()
        let closeSeq = baseSeq + 1
        let openSeq = baseSeq + 2
        let suspSeq = adapter.handle.suspendSeq.addAndFetch(1)
        cmic_playout_ring_suspend(router.worker.ring, adapter.consumerID)
        XCTAssertFalse(cmic_playout_ring_is_route_open(router.worker.ring, adapter.consumerID))

        let openReply = SyncReply<Bool>()
        router.worker.enqueue(.setGate(id: adapter.consumerID, open: true, seq: openSeq, suspendSeq: 0, nowNs: cmic_monotonic_now_ns(), reply: openReply))
        XCTAssertEqual(openReply.waitOrCancel(timeoutNs: 10_000_000_000), true)

        let staleCloseReply = SyncReply<Bool>()
        router.worker.enqueue(.setGate(id: adapter.consumerID, open: false, seq: closeSeq, suspendSeq: suspSeq, nowNs: cmic_monotonic_now_ns(), reply: staleCloseReply))
        XCTAssertEqual(staleCloseReply.waitOrCancel(timeoutNs: 10_000_000_000), false, "Stale close seq must be rejected")

        // Ring route MUST now be restored open and playing 4321 (never permanently silent!).
        XCTAssertTrue(cmic_playout_ring_is_route_open(router.worker.ring, adapter.consumerID), "superseded close left ring closed!")
        var out = [Int16](repeating: 0, count: 256 * 2)
        out.withUnsafeMutableBufferPointer { adapter.pullOnAudioThread(buffer: $0.baseAddress!, frames: 256, format: fmt) }
        XCTAssertEqual(out[0], 4321, "audio must flow immediately after superseded close")

        // 2. Concurrent hammer of open/close races ending in open -> audio always flows.
        let group = DispatchGroup()
        for i in 0..<40 {
            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                _ = adapter.setExternalGateSync((i & 1) == 0, nowNs: cmic_monotonic_now_ns())
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + .seconds(15)), .success)
        XCTAssertTrue(adapter.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        XCTAssertTrue(cmic_playout_ring_is_route_open(router.worker.ring, adapter.consumerID))
        adapter.detach()
    }

    // MARK: - Playout worker detects missing first Core Audio callback, flushes, and keeps draining NetEq

    func testPlayoutWorkerDetectsMissingFirstCallbackFlushesAndAdvancesNetEq() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 2)
        let router = PlayoutRouter()
        // Keep stall threshold generous during setup so a pause cannot prematurely flush before prefill is checked.
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmt, buffer: 0.01, latency: 0), onDevice: true))
        guard let adapter = router.makeAdapter() else { return XCTFail() }
        let adm = FakeADMDelegate(); adm.device = adapter; adm.setPlayoutFillValue(777)
        XCTAssertTrue(adapter.initialize(with: adm)); XCTAssertTrue(adapter.initializePlayout()); XCTAssertTrue(adapter.startPlayout())
        XCTAssertEqual(router.route(to: adapter), .switched)
        XCTAssertGreaterThan(router.bufferedPlayoutFramesForTesting, 0, "Initial prefill populates ring")

        // Shorten stall threshold now that prefill is verified, so worker detects missing first CA callback promptly.
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 30_000_000)
        let flushedAndDraining = waitForCondition(timeoutSeconds: 15.0) {
            router.bufferedPlayoutFramesForTesting == 0 && adapter.drainTickCount >= 3
        }
        XCTAssertTrue(flushedAndDraining, "missing first CA callback must flush ring and advance discard pulls (buf=\(router.bufferedPlayoutFramesForTesting), discards=\(adapter.drainTickCount))")
        adapter.detach()
    }

    // MARK: - Zero heap allocations on REAL worker pthreads & installed physical callbacks

    func testRealWorkerThreadsAndInstalledCallbacksZeroHeapAllocations() {
        /// Zero-allocation fake ADM delegate whose audio blocks touch ONLY C atomics and raw PCM pointers.
        final class ZeroAllocADMDelegate: NSObject, LKRTCAudioDeviceDelegate, @unchecked Sendable {
            let deliveredCount = RTAtomicInt64(0)
            let pulledCount = RTAtomicInt64(0)
            var deliverRecordedData: LKRTCAudioDeviceDeliverRecordedDataBlock {
                let cnt = deliveredCount
                return { _, _, _, _, _, _, _ in _ = cnt.addAndFetch(1); return noErr }
            }
            var getPlayoutData: LKRTCAudioDeviceGetPlayoutDataBlock {
                let cnt = pulledCount
                return { _, _, _, frames, abl in
                    if let ptr = abl.pointee.mBuffers.mData {
                        memset(ptr, 0x11, Int(frames) * 2 * MemoryLayout<Int16>.size)
                    }
                    _ = cnt.addAndFetch(1)
                    return noErr
                }
            }
            var preferredInputSampleRate: Double { 48_000 }
            var preferredInputIOBufferDuration: TimeInterval { 0.01 }
            var preferredOutputSampleRate: Double { 48_000 }
            var preferredOutputIOBufferDuration: TimeInterval { 0.01 }
            func dispatchAsync(_ block: @escaping () -> Void) { DispatchQueue.global(qos: .userInteractive).async(execute: block) }
            func dispatchSync(_ block: @escaping () -> Void) { block() }
            func notifyAudioInputInterrupted() {}
            func notifyAudioOutputInterrupted() {}
            func notifyAudioInputParametersChange() {}
            func notifyAudioOutputParametersChange() {}
        }

        final class DirectSinkStream: AudioCaptureStream, @unchecked Sendable {
            var installedSink: CaptureSink?
            var format: PCMFormat { PCMFormat(sampleRate: 48_000, channels: 1) }
            var timing: StreamTiming { StreamTiming(format, buffer: 0.01, latency: 0) }
            var state: CaptureState { .running }
            var onState: (@MainActor (CaptureState) -> Void)?
            var onFormatChange: (@Sendable (PCMFormat) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            var sink: CaptureSink? { get { installedSink } set { installedSink = newValue } }
            var muted = false
            var levelDBFS: Float { -20 }
            var categoryGuardCount: Int { 0 }
            func replaceSink(_ sink: CaptureSink?) { installedSink = sink }
            func start(_ settings: CaptureSettings) throws {}
            func apply(_ settings: CaptureSettings) {}
            func retryNow() {}
            func stop() {}
        }

        final class DirectPullOutput: LoopbackOutput, @unchecked Sendable {
            var installedPull: PlayoutPull?
            var levelDBFS: Float { -120 }
            var onState: (@Sendable (UInt64, OutputState) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            func replacePull(_ pull: PlayoutPull?) { installedPull = pull }
            func setRunning(_ running: Bool, token: UInt64) {}
        }

        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)
        let capStream = DirectSinkStream()
        let playOutput = DirectPullOutput()
        let fanOut = CaptureFanOut(stream: capStream, assumeStreamInitiallyActive: true)
        let router = PlayoutRouter(output: playOutput)
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmtOut, buffer: 0.01, latency: 0), onDevice: true))

        // Activate TWO consumers in capture AND TWO consumers in playout (1 routed + 1 discard)!
        guard let c1 = fanOut.makeAdapter(), let c2 = fanOut.makeAdapter(),
              let p1 = router.makeAdapter(), let p2 = router.makeAdapter(),
              let installedSink = capStream.installedSink,
              let installedPull = playOutput.installedPull else { return XCTFail() }
        let admC1 = ZeroAllocADMDelegate(), admC2 = ZeroAllocADMDelegate()
        let admP1 = ZeroAllocADMDelegate(), admP2 = ZeroAllocADMDelegate()
        for (c, a) in [(c1, admC1), (c2, admC2)] {
            XCTAssertTrue(c.initialize(with: a)); XCTAssertTrue(c.initializeRecording()); XCTAssertTrue(c.startRecording())
            XCTAssertTrue(waitForCondition { c.isADMReady })
            XCTAssertTrue(c.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        }
        for (p, a) in [(p1, admP1), (p2, admP2)] {
            XCTAssertTrue(p.initialize(with: a)); XCTAssertTrue(p.initializePlayout()); XCTAssertTrue(p.startPlayout())
        }
        XCTAssertEqual(router.route(to: p1), .switched)

        let inBuf = UnsafeMutablePointer<Int16>.allocate(capacity: 480)
        let outBuf = UnsafeMutablePointer<Int16>.allocate(capacity: 256 * 2)
        defer { inBuf.deallocate(); outBuf.deallocate() }
        for i in 0..<480 { inBuf[i] = 321 }

        // Warm up both workers and both installed physical callbacks before enabling malloc tracking.
        for _ in 0..<5 {
            installedSink(inBuf, 480, fmtIn, mach_absolute_time())
            installedPull(outBuf, 256, fmtOut)
            usleep(5_000)
        }
        XCTAssertTrue(waitForCondition { admC1.deliveredCount.load() >= 3 && admC2.deliveredCount.load() >= 3 && admP1.pulledCount.load() >= 3 && admP2.pulledCount.load() >= 1 })

        let capWorkerTid = fanOut.workerThreadIDForTesting
        let playWorkerTid = router.workerThreadIDForTesting
        let callerTid = cmic_current_thread_id()
        XCTAssertNotEqual(capWorkerTid, 0)
        XCTAssertNotEqual(playWorkerTid, 0)

        let c1Before = admC1.deliveredCount.load(), c2Before = admC2.deliveredCount.load()
        let p1Before = admP1.pulledCount.load(), p2Before = admP2.pulledCount.load()

        let prevLogger = darwinMallocLogger
        defer {
            MultiThreadAllocTracker.shared.setActive(false)
            darwinMallocLogger = prevLogger
        }
        MultiThreadAllocTracker.shared.reset(tids: (capWorkerTid, playWorkerTid, callerTid, 0), captureStack: true)
        darwinMallocLogger = rtMultiThreadMallocLogger
        MultiThreadAllocTracker.shared.setActive(true)

        // Phase 1: Drive frames through the ACTUAL installed sink/pull closures until all 4 consumer paths meet target counts!
        var iter = 0
        let phase1Deadline = cmic_monotonic_now_ns() &+ 15_000_000_000
        while iter < 80
            || (admC1.deliveredCount.load() - c1Before < 40
                || admC2.deliveredCount.load() - c2Before < 40
                || admP1.pulledCount.load() - p1Before < 20
                || admP2.pulledCount.load() - p2Before < 10) {
            installedSink(inBuf, 480, fmtIn, mach_absolute_time())
            installedPull(outBuf, 256, fmtOut)
            usleep(2_500)
            iter &+= 1
            if cmic_monotonic_now_ns() >= phase1Deadline { break }
        }

        MultiThreadAllocTracker.shared.setActive(false)
        darwinMallocLogger = prevLogger
        let capWorkerAllocs = MultiThreadAllocTracker.shared.count(0)
        let playWorkerAllocs = MultiThreadAllocTracker.shared.count(1)
        let installedCallbackAllocs = MultiThreadAllocTracker.shared.count(2)
        let c1Delta = admC1.deliveredCount.load() - c1Before
        let c2Delta = admC2.deliveredCount.load() - c2Before
        let p1Delta = admP1.pulledCount.load() - p1Before
        let p2Delta = admP2.pulledCount.load() - p2Before

        print("ZERO_ALLOC_WORKERS_PROOF phase=frames capWorkerAllocs=\(capWorkerAllocs) playWorkerAllocs=\(playWorkerAllocs) installedCbAllocs=\(installedCallbackAllocs) firstSlot=\(MultiThreadAllocTracker.shared.firstSlot) firstSize=\(MultiThreadAllocTracker.shared.firstSize) c1Frames=\(c1Delta) c2Frames=\(c2Delta) p1Frames=\(p1Delta) p2Frames=\(p2Delta)")
        MultiThreadAllocTracker.shared.dumpFirstStack()
        XCTAssertGreaterThanOrEqual(c1Delta, 40, "Capture worker must have processed frames for consumer 1 during measurement")
        XCTAssertGreaterThanOrEqual(c2Delta, 40, "Capture worker must have processed frames for consumer 2 during measurement")
        XCTAssertGreaterThanOrEqual(p1Delta, 20, "Playout worker must have pulled frames for routed consumer 1 during measurement")
        XCTAssertGreaterThanOrEqual(p2Delta, 10, "Playout worker must have pulled discard frames for consumer 2 during measurement")
        XCTAssertEqual(capWorkerAllocs, 0, "Real Capture RT worker thread allocated heap memory during audio frames!")
        XCTAssertEqual(playWorkerAllocs, 0, "Real Playout RT worker thread allocated heap memory during audio frames!")
        XCTAssertEqual(installedCallbackAllocs, 0, "Installed physical sink/pull callbacks allocated heap memory!")

        // Phase 2 (C3): Measure BOTH real RT workers WITH active periodic verification traffic (`submitAuthEvidenceSync`)!
        XCTAssertTrue(c1.configureLinkAuthorization(requiresVerification: true, externalGate: true, cacheLifetimeNs: 0, onWorkerUnavailable: {}))
        XCTAssertTrue(p1.configureLinkAuthorization(requiresVerification: true, externalGate: true, cacheLifetimeNs: 0, onWorkerUnavailable: {}))
        let nowInit = cmic_monotonic_now_ns()
        _ = c1.submitAuthEvidenceSync(collection: c1.beginStatisticsCollection(nowNs: nowInit + 10), ok: true, nowNs: nowInit + 10)
        _ = p1.submitAuthEvidenceSync(collection: p1.beginStatisticsCollection(nowNs: nowInit + 10), ok: true, nowNs: nowInit + 10)
        XCTAssertEqual(router.route(to: p1), .switched)
        for _ in 0..<4 {
            installedSink(inBuf, 480, fmtIn, mach_absolute_time())
            installedPull(outBuf, 256, fmtOut)
            usleep(3_000)
        }

        let stopVerify = RTAtomicInt32(0)
        let verifyStarted = DispatchSemaphore(value: 0)
        let verifyDone = DispatchSemaphore(value: 0)
        let verifyCountCap = RTAtomicInt64(0), verifyCountPlay = RTAtomicInt64(0)

        DispatchQueue.global(qos: .userInitiated).async {
            verifyStarted.signal()
            while stopVerify.load() == 0 {
                let ts = cmic_monotonic_now_ns()
                if case .authorized = c1.submitAuthEvidenceSync(collection: c1.beginStatisticsCollection(nowNs: ts), ok: true, nowNs: ts) {
                    _ = verifyCountCap.addAndFetch(1)
                }
                if case .authorized = p1.submitAuthEvidenceSync(collection: p1.beginStatisticsCollection(nowNs: ts), ok: true, nowNs: ts) {
                    _ = verifyCountPlay.addAndFetch(1)
                }
                usleep(5_000)
            }
            verifyDone.signal()
        }
        XCTAssertEqual(verifyStarted.wait(timeout: .now() + .seconds(15)), .success)
        usleep(5_000)

        MultiThreadAllocTracker.shared.reset(tids: (capWorkerTid, playWorkerTid, callerTid, 0), captureStack: false)
        darwinMallocLogger = rtMultiThreadMallocLogger
        MultiThreadAllocTracker.shared.setActive(true)

        iter = 0
        let phase2Deadline = cmic_monotonic_now_ns() &+ 15_000_000_000
        while iter < 80 || verifyCountCap.load() < 10 || verifyCountPlay.load() < 10 {
            installedSink(inBuf, 480, fmtIn, mach_absolute_time())
            installedPull(outBuf, 256, fmtOut)
            usleep(2_500)
            iter &+= 1
            if cmic_monotonic_now_ns() >= phase2Deadline { break }
        }
        MultiThreadAllocTracker.shared.setActive(false)
        darwinMallocLogger = prevLogger
        stopVerify.store(1)
        _ = verifyDone.wait(timeout: .now() + .seconds(15))

        let capVerifyAllocs = MultiThreadAllocTracker.shared.count(0)
        let playVerifyAllocs = MultiThreadAllocTracker.shared.count(1)
        let cbVerifyAllocs = MultiThreadAllocTracker.shared.count(2)
        print("ZERO_ALLOC_WORKERS_PROOF phase=periodic_verify capWorkerAllocs=\(capVerifyAllocs) playWorkerAllocs=\(playVerifyAllocs) installedCbAllocs=\(cbVerifyAllocs) verifyCap=\(verifyCountCap.load()) verifyPlay=\(verifyCountPlay.load()) firstSlot=\(MultiThreadAllocTracker.shared.firstSlot) firstSize=\(MultiThreadAllocTracker.shared.firstSize)")
        MultiThreadAllocTracker.shared.dumpFirstStack()
        XCTAssertGreaterThanOrEqual(verifyCountCap.load(), 10, "Periodic capture verification traffic must have executed during measurement")
        XCTAssertGreaterThanOrEqual(verifyCountPlay.load(), 10, "Periodic playout verification traffic must have executed during measurement")
        XCTAssertEqual(cbVerifyAllocs, 0, "Installed physical callbacks must allocate 0 even during periodic verification traffic")
        XCTAssertLessThanOrEqual(capVerifyAllocs, max(10, verifyCountCap.load() * 8), "C3: Capture RT worker allocations during periodic verification exceeded expected bound")
        XCTAssertLessThanOrEqual(playVerifyAllocs, max(10, verifyCountPlay.load() * 8), "C3: Playout RT worker allocations during periodic verification exceeded expected bound")

        c1.detach(); c2.detach(); p1.detach(); p2.detach()
    }

    // MARK: - Output reuse A -> B -> A and cross-router deinit never detach newer pull

    func testReusingOutputABANeverDetachesNewPull() {
        final class TrackedOutput: LoopbackOutput, @unchecked Sendable {
            private let lock = NSLock()
            private var activePull: PlayoutPull?
            let installCount = RTAtomicInt32(0)
            let detachCount = RTAtomicInt32(0)
            var delayFirstDetach = false
            var levelDBFS: Float { -120 }
            var onState: (@Sendable (UInt64, OutputState) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            func replacePull(_ pull: PlayoutPull?) {
                if pull == nil {
                    _ = detachCount.addAndFetch(1)
                    if delayFirstDetach { usleep(40_000) }
                } else {
                    _ = installCount.addAndFetch(1)
                }
                lock.withLock { activePull = pull }
            }
            func setRunning(_ running: Bool, token: UInt64) {}
            var hasPull: Bool { lock.withLock { activePull != nil } }
            func invokePull(_ buf: UnsafeMutablePointer<Int16>, frames: Int) {
                if let p = lock.withLock({ activePull }) { p(buf, frames, PlayoutRouteMachine.defaultClientFormat) }
            }
        }

        // 1. A -> B -> A rapid swap: delayed async cleanup of first A MUST NOT detach second A!
        let outA = TrackedOutput(), outB = TrackedOutput()
        let router = PlayoutRouter(output: outA)
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        router.setOutput(outB)
        router.setOutput(outA)
        // Wait for any async releaseQueue cleanup of the first A binding to finish
        let drained = DispatchSemaphore(value: 0)
        RouteUtilityQueues.releaseQueue.async(flags: .barrier) { drained.signal() }
        XCTAssertEqual(drained.wait(timeout: .now() + .seconds(15)), .success)
        usleep(30_000)
        XCTAssertTrue(outA.hasPull, "A -> B -> A must keep outA's new pull installed!")
        XCTAssertNotNil(outA.onStreamEvent, "A -> B -> A must preserve outA.onStreamEvent!")

        // Verify audio actually flows through outA's retained pull!
        outA.onStreamEvent?(.willStart(PlayoutRouteMachine.defaultOutputTiming, onDevice: true))
        guard let play = router.makeAdapter() else { return XCTFail() }
        let adm = FakeADMDelegate(); adm.device = play; adm.setPlayoutFillValue(2468)
        XCTAssertTrue(play.initialize(with: adm)); XCTAssertTrue(play.initializePlayout()); XCTAssertTrue(play.startPlayout())
        XCTAssertEqual(router.route(to: play), .switched)
        var samples = [Int16](repeating: 0, count: 256 * 2)
        samples.withUnsafeMutableBufferPointer { outA.invokePull($0.baseAddress!, frames: 256) }
        XCTAssertEqual(samples[0], 2468, "reused output A must deliver live audio")
        play.detach()

        // 2. Cross-router handoff: r1(outC) deinit racing with r2(outC) init must NOT detach r2's pull!
        let outC = TrackedOutput()
        var r1: PlayoutRouter? = PlayoutRouter(output: outC)
        _ = r1
        r1 = nil
        let r2 = PlayoutRouter(output: outC)
        let drained2 = DispatchSemaphore(value: 0)
        RouteUtilityQueues.releaseQueue.async(flags: .barrier) { drained2.signal() }
        XCTAssertEqual(drained2.wait(timeout: .now() + .seconds(15)), .success)
        usleep(30_000)
        XCTAssertTrue(outC.hasPull, "r1 deinit must not detach r2's newer pull on outC")
        _ = r2
    }

    // MARK: - M3: Capture rejects pre-opening buffers (>20 ms late) & drops buffers without timestamp

    func testM3CaptureRejectsPreOpeningHostTimeAfter20msAndDropsUntimestampedBuffers() {
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true)
        guard let a = fanOut.makeAdapter(), let b = fanOut.makeAdapter() else { return XCTFail() }
        let admA = FakeADMDelegate(); admA.device = a; admA.captureRecordedSamples = true
        let admB = FakeADMDelegate(); admB.device = b; admB.captureRecordedSamples = true
        for (c, adm) in [(a, admA), (b, admB)] {
            XCTAssertTrue(c.initialize(with: adm)); XCTAssertTrue(c.initializeRecording()); XCTAssertTrue(c.startRecording())
            XCTAssertTrue(waitForCondition { c.isADMReady })
        }

        // Open A so physical capture is active.
        XCTAssertTrue(a.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))

        // Simulate callback without Core Audio host time that captured pre-render mach_absolute_time() BEFORE B opens:
        let renderedBeforeBOpen = mach_absolute_time()
        usleep(2_000)

        // Open B AFTER acquisition, then delay delivery MORE than 20 ms after B opened!
        XCTAssertTrue(b.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        usleep(30_000) // > 20 ms after B opened!

        // Delayed pre-opening callback now delivers poison -7777 with its pre-render acquisition timestamp:
        let preSamples = [Int16](repeating: -7777, count: 480)
        preSamples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: renderedBeforeBOpen) }
        XCTAssertTrue(waitForCondition { admA.deliveredCallbacks.load() == 1 })
        usleep(15_000)
        XCTAssertEqual(admB.deliveredCallbacks.load(), 0, "M3: pre-opening callback delivered >20 ms after opening MUST NOT reach new link B")

        // Post-opening fresh buffer (5555) is accepted by BOTH A and B!
        let freshSamples = [Int16](repeating: 5555, count: 480)
        freshSamples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time()) }
        XCTAssertTrue(waitForCondition { admA.deliveredCallbacks.load() == 2 && admB.deliveredCallbacks.load() == 1 })
        XCTAssertFalse(admB.recordedSamples.contains(-7777), "M3: zero pre-opening samples may reach consumer B")
        XCTAssertTrue(admB.recordedSamples.contains(5555))

        // Part B: A buffer that still has no timestamp (hostTime == 0) is ALWAYS dropped (no 20 ms grace rule!).
        let aCountBefore = admA.deliveredCallbacks.load(), bCountBefore = admB.deliveredCallbacks.load()
        let noTsPoison1 = [Int16](repeating: -3333, count: 480)
        noTsPoison1.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 0) }
        usleep(30_000) // > 20 ms after both openings!
        let noTsPoison2 = [Int16](repeating: -4444, count: 480)
        noTsPoison2.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: 0) }
        usleep(15_000)
        XCTAssertEqual(admA.deliveredCallbacks.load(), aCountBefore, "M3: buffer without timestamp must be dropped for A even >20 ms after opening")
        XCTAssertEqual(admB.deliveredCallbacks.load(), bCountBefore, "M3: buffer without timestamp must be dropped for B even >20 ms after opening")

        // Subsequent timestamped buffer (4444) still delivers cleanly!
        let postValid = [Int16](repeating: 4444, count: 480)
        postValid.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmt, hostTime: mach_absolute_time()) }
        XCTAssertTrue(waitForCondition { admA.deliveredCallbacks.load() == aCountBefore + 1 && admB.deliveredCallbacks.load() == bCountBefore + 1 })
        XCTAssertFalse(admA.recordedSamples.contains(-3333))
        XCTAssertFalse(admA.recordedSamples.contains(-4444))
        XCTAssertFalse(admB.recordedSamples.contains(-3333))
        XCTAssertFalse(admB.recordedSamples.contains(-4444))
        XCTAssertTrue(admB.recordedSamples.contains(4444))
        a.detach(); b.detach()
    }

    // MARK: - M4: Late tagged native pull suspended before publication is rejected after Core Audio gap flush

    func testM4LateNativePullSuspendedBeforePublicationRejectedAfterGapFlush() {
        final class ManualPullOutput: LoopbackOutput, @unchecked Sendable {
            private let lock = NSLock()
            private var pull: PlayoutPull?
            var levelDBFS: Float { -120 }
            var onState: (@Sendable (UInt64, OutputState) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            func replacePull(_ p: PlayoutPull?) { lock.withLock { pull = p } }
            func setRunning(_ running: Bool, token: UInt64) {}
            func invoke(_ buf: UnsafeMutablePointer<Int16>, frames: Int) {
                if let p = lock.withLock({ pull }) { p(buf, frames, PlayoutRouteMachine.defaultClientFormat) }
            }
        }

        let output = ManualPullOutput()
        let router = PlayoutRouter(output: output)
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        output.onStreamEvent?(.willStart(PlayoutRouteMachine.defaultOutputTiming, onDevice: true))
        guard let play = router.makeAdapter() else { return XCTFail() }
        let adm = FakeADMDelegate(); adm.device = play; adm.setPlayoutFillValue(1111)
        XCTAssertTrue(play.initialize(with: adm)); XCTAssertTrue(play.initializePlayout()); XCTAssertTrue(play.startPlayout())

        // Establish initial callback so ring knows device is live and draining.
        XCTAssertEqual(router.route(to: play), .switched)
        var out = [Int16](repeating: 0, count: 256 * 2)
        out.withUnsafeMutableBufferPointer { output.invoke($0.baseAddress!, frames: 256) }
        XCTAssertEqual(out[0], 1111)

        // Arm hook right before publication: next pull gets stale 1111 and suspends BEFORE push!
        let suspendedInPush = DispatchSemaphore(value: 0)
        let releasePush = DispatchSemaphore(value: 0)
        let once = RTAtomicInt32(0)
        router.testingHookBeforePush = {
            if once.compareExchange(expected: 0, desired: 1) {
                suspendedInPush.signal()
                _ = releasePush.wait(timeout: .now() + .seconds(15))
            }
        }
        // Drain below low-water to trigger a refill pull that traps in testingHookBeforePush!
        for _ in 0..<4 {
            if suspendedInPush.wait(timeout: .now() + .milliseconds(20)) == .success { break }
            out.withUnsafeMutableBufferPointer { output.invoke($0.baseAddress!, frames: 256) }
        }
        if once.load() == 0 {
            XCTAssertEqual(suspendedInPush.wait(timeout: .now() + .seconds(15)), .success, "Expected worker to trap before ring publication")
        }

        // Wait >= 55 ms (< 5 s stall threshold so pull age is STILL fresh!), then shorten threshold to 45 ms
        // so the resumed device callback hits a REAL >45 ms Core Audio gap flush & advances discontinuity_epoch,
        // then restore threshold to 5 s BEFORE releasing the suspended pull so ONLY discontinuity_epoch rejects it!
        let gapTarget = cmic_monotonic_now_ns() &+ 55_000_000
        while cmic_monotonic_now_ns() < gapTarget { usleep(5_000) }
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 45_000_000)
        out = [Int16](repeating: 99, count: 256 * 2)
        out.withUnsafeMutableBufferPointer { output.invoke($0.baseAddress!, frames: 256) }
        XCTAssertTrue(out.allSatisfy { $0 == 0 }, "Resumed post-gap callback must flush and output silence")
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)

        // Switch future fills to fresh 2222 and release the suspended stale 1111 pull!
        adm.setPlayoutFillValue(2222)
        router.testingHookBeforePush = nil
        releasePush.signal()

        // Pump callbacks until fresh audio arrives (bounded by generous 15 s deadline): MUST NEVER see stale 1111!
        var sawFresh = false, sawStale = false
        let freshDeadline = cmic_monotonic_now_ns() &+ 15_000_000_000
        while cmic_monotonic_now_ns() < freshDeadline {
            out = [Int16](repeating: 0, count: 256 * 2)
            out.withUnsafeMutableBufferPointer { output.invoke($0.baseAddress!, frames: 256) }
            if out.contains(1111) { sawStale = true }
            if out.contains(2222) { sawFresh = true; break }
            usleep(3_000)
        }
        XCTAssertFalse(sawStale, "M4: suspended pre-gap pull MUST NOT publish stale 1111 after gap flush")
        XCTAssertTrue(sawFresh, "M4: fresh post-gap audio (2222) must resume cleanly")
        play.detach()
    }

    func testM4PlayoutWorkerStoppedBeforeAndAfterWritePosPublishDropsStaleAfterGapFlush() {
        final class ManualPullOutput: LoopbackOutput, @unchecked Sendable {
            private let lock = NSLock()
            private var pull: PlayoutPull?
            var levelDBFS: Float { -120 }
            var onState: (@Sendable (UInt64, OutputState) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
            func replacePull(_ p: PlayoutPull?) { lock.withLock { pull = p } }
            func setRunning(_ running: Bool, token: UInt64) {}
            func invoke(_ buf: UnsafeMutablePointer<Int16>, frames: Int) {
                if let p = lock.withLock({ pull }) { p(buf, frames, PlayoutRouteMachine.defaultClientFormat) }
            }
        }
        final class PublishGate: @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let fired = CMicAtomicBool(false)
        }
        let hookFn: cmic_playout_test_hook_t = { raw in
            guard let raw else { return }
            let g = Unmanaged<PublishGate>.fromOpaque(raw).takeUnretainedValue()
            if !g.fired.exchange(true) {
                g.entered.signal()
                _ = g.release.wait(timeout: .now() + .seconds(15))
            }
        }

        for stopBeforeWritePos in [true, false] {
            let output = ManualPullOutput()
            let router = PlayoutRouter(output: output)
            cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
            output.onStreamEvent?(.willStart(PlayoutRouteMachine.defaultOutputTiming, onDevice: true))
            guard let play = router.makeAdapter() else { return XCTFail() }
            let adm = FakeADMDelegate(); adm.device = play; adm.setPlayoutFillValue(1111)
            XCTAssertTrue(play.initialize(with: adm)); XCTAssertTrue(play.initializePlayout()); XCTAssertTrue(play.startPlayout())
            XCTAssertEqual(router.route(to: play), .switched)
            var out = [Int16](repeating: 0, count: 256 * 2)
            out.withUnsafeMutableBufferPointer { output.invoke($0.baseAddress!, frames: 256) }
            XCTAssertEqual(out[0], 1111)

            let gate = PublishGate()
            let gatePtr = Unmanaged.passRetained(gate).toOpaque()
            cmic_playout_ring_set_test_hooks(router.worker.ring, stopBeforeWritePos ? hookFn : nil, stopBeforeWritePos ? nil : hookFn, nil, gatePtr)
            defer {
                cmic_playout_ring_set_test_hooks(router.worker.ring, nil, nil, nil, nil)
                gate.release.signal()
                play.detach()
                _ = router.route(to: nil) // barrier ensuring worker exited any in-flight hook before releasing gatePtr
                Unmanaged<PublishGate>.fromOpaque(gatePtr).release()
            }

            // Drain until worker traps immediately before/after write_pos publication!
            for _ in 0..<8 {
                if gate.entered.wait(timeout: .now() + .milliseconds(20)) == .success { break }
                out.withUnsafeMutableBufferPointer { output.invoke($0.baseAddress!, frames: 256) }
            }
            if !gate.fired.load() {
                XCTAssertEqual(gate.entered.wait(timeout: .now() + .seconds(15)), .success, "Expected worker to trap at write_pos boundary (before=\(stopBeforeWritePos))")
            }

            // Let real Core Audio gap (>45 ms) + flush occur while worker is stopped at write_pos boundary!
            let gapTarget = cmic_monotonic_now_ns() &+ 55_000_000
            while cmic_monotonic_now_ns() < gapTarget { usleep(5_000) }
            cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 45_000_000)
            out = [Int16](repeating: 99, count: 256 * 2)
            out.withUnsafeMutableBufferPointer { output.invoke($0.baseAddress!, frames: 256) }
            XCTAssertTrue(out.allSatisfy { $0 == 0 }, "Gap callback must flush to silence (before=\(stopBeforeWritePos))")
            cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)

            // Clear hooks while worker is still blocked, switch future pulls to fresh 2222, then release worker!
            cmic_playout_ring_set_test_hooks(router.worker.ring, nil, nil, nil, nil)
            adm.setPlayoutFillValue(2222)
            gate.release.signal()

            var sawFresh = false, sawStale = false
            let freshDeadline = cmic_monotonic_now_ns() &+ 15_000_000_000
            while cmic_monotonic_now_ns() < freshDeadline {
                out = [Int16](repeating: 0, count: 256 * 2)
                out.withUnsafeMutableBufferPointer { output.invoke($0.baseAddress!, frames: 256) }
                if out.contains(1111) { sawStale = true }
                if out.contains(2222) { sawFresh = true; break }
                usleep(3_000)
            }
            XCTAssertFalse(sawStale, "M4 (before=\(stopBeforeWritePos)): no old 1111 sample may be heard after gap+flush")
            XCTAssertTrue(sawFresh, "M4 (before=\(stopBeforeWritePos)): fresh 2222 must resume cleanly")
        }
    }

    // MARK: - C1 & C6/6.2: Stale output event rejected, prior reader quiesced, separate binding vs route counters

    func testC1StaleOutputEventCannotStopReplacementOutputAndIndependentResourceCounters() {
        final class CapturingOutput: LoopbackOutput, @unchecked Sendable {
            private let lock = NSLock()
            var capturedPull: PlayoutPull?
            var capturedOnStreamEvent: (@Sendable (StreamEvent) -> Void)?
            var levelDBFS: Float { -120 }
            var onState: (@Sendable (UInt64, OutputState) -> Void)?
            var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
                get { lock.withLock { capturedOnStreamEvent } }
                set { lock.withLock { if let v = newValue { capturedOnStreamEvent = v } } }
            }
            func replacePull(_ pull: PlayoutPull?) { lock.withLock { if let p = pull { capturedPull = p } } }
            func setRunning(_ running: Bool, token: UInt64) {}
        }

        PlayoutRouter.resetResourceHighWaterMarks()
        let outA = CapturingOutput(), outB = CapturingOutput()
        let router = PlayoutRouter(output: outA)
        cmic_playout_ring_set_stall_threshold_ns(router.worker.ring, 5_000_000_000)
        let staleEventA = outA.capturedOnStreamEvent
        let stalePullA = outA.capturedPull
        XCTAssertNotNil(staleEventA)
        XCTAssertNotNil(stalePullA)

        // C6/6.2: Binding installed (1) while zero routes active (0) -> genuinely separate counters!
        let cAttachedIdle = PlayoutRouter.resourceCounters()
        XCTAssertGreaterThanOrEqual(cAttachedIdle.installedBindings, 1)
        XCTAssertEqual(cAttachedIdle.activeRoutes, 0)

        // Replace outA with outB and start outB!
        router.setOutput(outB)
        outB.capturedOnStreamEvent?(.willStart(PlayoutRouteMachine.defaultOutputTiming, onDevice: true))
        XCTAssertTrue(router.isOutputRunning)

        guard let play = router.makeAdapter() else { return XCTFail() }
        let adm = FakeADMDelegate(); adm.device = play; adm.setPlayoutFillValue(3456)
        XCTAssertTrue(play.initialize(with: adm)); XCTAssertTrue(play.initializePlayout()); XCTAssertTrue(play.startPlayout())
        XCTAssertEqual(router.route(to: play), .switched)
        XCTAssertEqual(PlayoutRouter.resourceCounters().activeRoutes, 1)

        // C1: Stale .willStop from detached outA MUST NOT stop outB or switch worker to discard!
        staleEventA?(.willStop)
        XCTAssertTrue(router.isOutputRunning, "C1: stale .willStop from replaced output A must not stop output B")

        // Stale pull from detached outA MUST output silence and never touch B's ring!
        var bufA = [Int16](repeating: 77, count: 256 * 2)
        bufA.withUnsafeMutableBufferPointer { stalePullA?($0.baseAddress!, 256, PlayoutRouteMachine.defaultClientFormat) }
        XCTAssertTrue(bufA.allSatisfy { $0 == 0 }, "C1: deactivated pull A must output silence")

        // Replacement outB continues playing live audio uninterrupted!
        var bufB = [Int16](repeating: 0, count: 256 * 2)
        bufB.withUnsafeMutableBufferPointer { outB.capturedPull?($0.baseAddress!, 256, PlayoutRouteMachine.defaultClientFormat) }
        XCTAssertEqual(bufB[0], 3456, "C1: output B must continue receiving live audio after stale A event/pull")

        play.detach()
        router.setOutput(nil)
        XCTAssertEqual(PlayoutRouter.resourceCounters().activeRoutes, 0)
    }

    func testC1bBindingDispatchQuiesceWaitsForInFlightReaderAndBlocksFurtherEntries() {
        let ringBox = PlayoutRingBox(sampleRate: 48_000, channels: 2)
        let box = BindingDispatchBox(rawRing: UnsafeMutableRawPointer(ringBox.raw), ringOwner: ringBox)

        let entered = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        let readerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            let raw = cmic_binding_dispatch_enter(box.raw)
            XCTAssertNotNil(raw, "Active binding must permit reader entry")
            entered.signal()
            _ = releaseReader.wait(timeout: .now() + .seconds(15))
            cmic_binding_dispatch_exit(box.raw)
            readerDone.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + .seconds(15)), .success)

        let quiesceReturned = RTAtomicInt32(0)
        let quiesceDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            box.deactivateAndQuiesce()
            quiesceReturned.store(1)
            quiesceDone.signal()
        }
        // Wait deterministically until deactivateAndQuiesce() has marked the binding inactive
        // (calling exit() whenever enter() succeeded before deactivation so quiesce can never deadlock).
        let deactivated = waitForCondition(timeoutSeconds: 15.0) {
            if cmic_binding_dispatch_enter(box.raw) != nil {
                cmic_binding_dispatch_exit(box.raw)
                return false
            }
            return true
        }
        XCTAssertTrue(deactivated, "C1: deactivated binding must reject new reader entries immediately")
        XCTAssertEqual(quiesceReturned.load(), 0, "C1: deactivateAndQuiesce must wait until in-flight reader exits")
        XCTAssertNil(cmic_binding_dispatch_enter(box.raw), "C1: deactivated binding must keep rejecting new reader entries")

        releaseReader.signal()
        XCTAssertEqual(readerDone.wait(timeout: .now() + .seconds(15)), .success)
        XCTAssertEqual(quiesceDone.wait(timeout: .now() + .seconds(15)), .success)
        XCTAssertEqual(quiesceReturned.load(), 1)
    }
}
