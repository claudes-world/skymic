// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicOutputRT
import Foundation
import XCTest

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

private final class AtomicInt: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    @discardableResult
    func increment() -> Int {
        lock.withLock {
            _value += 1
            return _value
        }
    }
    var value: Int {
        lock.withLock { _value }
    }
}

private struct SendableRTPtr: @unchecked Sendable {
    let raw: MicOutputRTStateRef
}

private struct SendableOpaquePtr: @unchecked Sendable {
    let raw: UnsafeMutableRawPointer
}

private final class TestPullBox: @unchecked Sendable {
    let fn: @Sendable (UnsafeMutablePointer<Int16>, Int, Double, Int) -> Void
    init(_ fn: @escaping @Sendable (UnsafeMutablePointer<Int16>, Int, Double, Int) -> Void) {
        self.fn = fn
    }
}

private let testTrampoline: MicOutputRTPullTrampoline = { context, samples, frameCount, sampleRate, channels in
    let box = Unmanaged<TestPullBox>.fromOpaque(context).takeUnretainedValue()
    box.fn(samples, Int(frameCount), sampleRate, Int(channels))
}

final class CMicOutputRTTests: XCTestCase {
    func testSilenceWhenNoPullInstalled() {
        guard let rt = mic_output_rt_state_create(48_000, 2, 1024, testTrampoline) else {
            return XCTFail("Failed to create RT state")
        }
        defer { mic_output_rt_state_destroy(rt) }

        mic_output_rt_set_render_enabled(rt, true)

        let frames = 480
        var samples = [Int16](repeating: 12_345, count: frames * 2)
        var flags: AudioUnitRenderActionFlags = []
        var ts = AudioTimeStamp()

        let status = samples.withUnsafeMutableBytes { rawBuf -> OSStatus in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(rawBuf.count),
                    mData: rawBuf.baseAddress
                )
            )
            return mic_output_rt_render_callback(
                UnsafeMutableRawPointer(rt),
                &flags,
                &ts,
                0,
                UInt32(frames),
                &abl
            )
        }

        XCTAssertEqual(status, noErr)
        XCTAssertTrue(samples.allSatisfy { $0 == 0 })
        XCTAssertTrue(flags.contains(.unitRenderAction_OutputIsSilence))

        let snap = mic_output_rt_snapshot(rt)
        XCTAssertEqual(snap.callbackCount, 1)
        XCTAssertEqual(snap.totalFramesRendered, UInt64(frames))
        XCTAssertEqual(snap.renderErrorCount, 0)
        XCTAssertEqual(snap.levelDBFS, -120.0, accuracy: 0.01)
    }

    func testPullInvokedComputesLevelAndMetrics() {
        guard let rt = mic_output_rt_state_create(48_000, 2, 1024, testTrampoline) else {
            return XCTFail("Failed to create RT state")
        }
        defer {
            if let old = mic_output_rt_replace_pull(rt, nil) {
                Unmanaged<TestPullBox>.fromOpaque(old).release()
            }
            mic_output_rt_state_destroy(rt)
        }

        let box = TestPullBox { ptr, frames, rate, ch in
            XCTAssertEqual(rate, 48_000)
            XCTAssertEqual(ch, 2)
            // Constant half-scale (+/-16384) -> RMS = 0.5 -> -6.02 dBFS
            for i in 0..<(frames * ch) {
                ptr[i] = (i % 2 == 0) ? 16_384 : -16_384
            }
        }
        let ptr = Unmanaged.passRetained(box).toOpaque()
        _ = mic_output_rt_replace_pull(rt, ptr)
        mic_output_rt_set_render_enabled(rt, true)

        let frames = 480
        var samples = [Int16](repeating: 0, count: frames * 2)
        var flags: AudioUnitRenderActionFlags = []

        let s1 = samples.withUnsafeMutableBufferPointer { buf in
            mic_output_rt_process_buffer(rt, buf.baseAddress!, UInt32(frames), &flags)
        }
        XCTAssertEqual(s1, noErr)
        XCTAssertFalse(flags.contains(.unitRenderAction_OutputIsSilence))
        XCTAssertEqual(samples[0], 16_384)
        XCTAssertEqual(samples[1], -16_384)

        // Sleep at least 5 ms on the monotonic clock (retrying on EINTR).
        let sleepStartNs = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - sleepStartNs < 5_000_000 {
            usleep(1_000)
        }
        flags = []
        let s2 = samples.withUnsafeMutableBufferPointer { buf in
            mic_output_rt_process_buffer(rt, buf.baseAddress!, UInt32(frames), &flags)
        }
        XCTAssertEqual(s2, noErr)

        let snap = mic_output_rt_snapshot(rt)
        XCTAssertEqual(snap.callbackCount, 2)
        XCTAssertEqual(snap.totalFramesRendered, UInt64(frames * 2))
        XCTAssertGreaterThan(snap.longestGapNs, 2_000_000)
        XCTAssertGreaterThan(snap.longestCallbackDurationNs, 0)
        XCTAssertEqual(snap.levelDBFS, -6.02, accuracy: 0.25)
    }

    func testRenderErrorOnUndersizedBuffer() {
        guard let rt = mic_output_rt_state_create(48_000, 2, 1024, testTrampoline) else {
            return XCTFail("Failed to create RT state")
        }
        defer { mic_output_rt_state_destroy(rt) }
        mic_output_rt_set_render_enabled(rt, true)

        var smallBuf = [Int16](repeating: 99, count: 10)
        var flags: AudioUnitRenderActionFlags = []
        var ts = AudioTimeStamp()

        let status = smallBuf.withUnsafeMutableBytes { rawBuf -> OSStatus in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 2,
                    mDataByteSize: UInt32(rawBuf.count),
                    mData: rawBuf.baseAddress
                )
            )
            return mic_output_rt_render_callback(
                UnsafeMutableRawPointer(rt),
                &flags,
                &ts,
                0,
                480, // needs 1920 bytes, only 20 provided
                &abl
            )
        }

        XCTAssertEqual(status, kAudioUnitErr_TooManyFramesToProcess)
        XCTAssertTrue(smallBuf.allSatisfy { $0 == 0 })
        XCTAssertTrue(flags.contains(.unitRenderAction_OutputIsSilence))
        let snap = mic_output_rt_snapshot(rt)
        XCTAssertEqual(snap.renderErrorCount, 1)
        XCTAssertEqual(snap.lastRenderError, kAudioUnitErr_TooManyFramesToProcess)
    }

    func testReplacePullBlocksUntilInFlightPullExits() {
        guard let rt = mic_output_rt_state_create(48_000, 2, 1024, testTrampoline) else {
            return XCTFail("Failed to create RT state")
        }
        defer {
            if let old = mic_output_rt_replace_pull(rt, nil) {
                Unmanaged<TestPullBox>.fromOpaque(old).release()
            }
            mic_output_rt_state_destroy(rt)
        }

        let enteredPullA = DispatchSemaphore(value: 0)
        let releasePullA = DispatchSemaphore(value: 0)
        let pullACalledAfterReplace = AtomicFlag()
        let replaceCompleted = DispatchSemaphore(value: 0)
        let pullBCalls = AtomicInt()

        let pullA = TestPullBox { _, _, _, _ in
            enteredPullA.signal()
            releasePullA.wait()
        }
        let pullB = TestPullBox { ptr, frames, _, ch in
            pullBCalls.increment()
            for i in 0..<(frames * ch) { ptr[i] = 7 }
        }

        let ptrA = Unmanaged.passRetained(pullA).toOpaque()
        _ = mic_output_rt_replace_pull(rt, ptrA)
        mic_output_rt_set_render_enabled(rt, true)

        let rtSendable = SendableRTPtr(raw: rt)
        let renderFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            var buf = [Int16](repeating: 0, count: 480 * 2)
            _ = buf.withUnsafeMutableBufferPointer { b in
                mic_output_rt_process_buffer(rtSendable.raw, b.baseAddress!, 480, nil)
            }
            renderFinished.signal()
        }

        XCTAssertEqual(enteredPullA.wait(timeout: .now() + 10), .success)

        // Start replacePull on another thread while pullA is still executing.
        let replaceStarted = DispatchSemaphore(value: 0)
        let ptrB = SendableOpaquePtr(raw: Unmanaged.passRetained(pullB).toOpaque())
        DispatchQueue.global(qos: .userInitiated).async {
            replaceStarted.signal()
            let old = mic_output_rt_replace_pull(rtSendable.raw, ptrB.raw)
            if let old {
                Unmanaged<TestPullBox>.fromOpaque(old).release()
            }
            replaceCompleted.signal()
        }
        XCTAssertEqual(replaceStarted.wait(timeout: .now() + 15), .success)

        // replacePull MUST NOT return while pullA is still inside its callback body.
        XCTAssertEqual(
            replaceCompleted.wait(timeout: .now() + .milliseconds(80)),
            .timedOut,
            "replacePull returned while old pull was still executing"
        )

        // Allow pullA to finish; replacePull must now complete promptly.
        releasePullA.signal()
        XCTAssertEqual(renderFinished.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(replaceCompleted.wait(timeout: .now() + 15), .success)

        // Subsequent render callbacks must call pullB, never pullA.
        var buf = [Int16](repeating: 0, count: 480 * 2)
        _ = buf.withUnsafeMutableBufferPointer { b in
            mic_output_rt_process_buffer(rt, b.baseAddress!, 480, nil)
        }
        XCTAssertFalse(pullACalledAfterReplace.value)
        XCTAssertEqual(pullBCalls.value, 1)
        XCTAssertEqual(buf[0], 7)
    }

    func testReplacePullConcurrentStressZeroPostRetirementCalls() {
        guard let rt = mic_output_rt_state_create(48_000, 2, 1024, testTrampoline) else {
            return XCTFail("Failed to create RT state")
        }
        defer {
            if let old = mic_output_rt_replace_pull(rt, nil) {
                Unmanaged<TestPullBox>.fromOpaque(old).release()
            }
            mic_output_rt_state_destroy(rt)
        }

        mic_output_rt_set_render_enabled(rt, true)

        let stopRendering = AtomicFlag()
        let postRetirementCalls = AtomicInt()
        let totalPullCalls = AtomicInt()
        let renderStarted = DispatchSemaphore(value: 0)
        let renderDone = DispatchSemaphore(value: 0)
        let rtSendable = SendableRTPtr(raw: rt)

        // Rapidly invoke the render callback on a background thread.
        DispatchQueue.global(qos: .userInteractive).async {
            renderStarted.signal()
            var buf = [Int16](repeating: 0, count: 256 * 2)
            while !stopRendering.value {
                _ = buf.withUnsafeMutableBufferPointer { b in
                    mic_output_rt_process_buffer(rtSendable.raw, b.baseAddress!, 256, nil)
                }
            }
            renderDone.signal()
        }
        XCTAssertEqual(renderStarted.wait(timeout: .now() + 15), .success)

        var currentRetiredFlag: AtomicFlag?
        for i in 0..<400 {
            let nextPtr: UnsafeMutableRawPointer?
            let nextFlag: AtomicFlag?
            if i % 7 == 0 {
                nextPtr = nil
                nextFlag = nil
            } else {
                let retired = AtomicFlag()
                let box = TestPullBox { ptr, frames, _, ch in
                    if retired.value {
                        postRetirementCalls.increment()
                    }
                    totalPullCalls.increment()
                    ptr[0] = 1
                    ptr[frames * ch - 1] = 1
                }
                nextPtr = Unmanaged.passRetained(box).toOpaque()
                nextFlag = retired
            }

            let oldPtr = mic_output_rt_replace_pull(rt, nextPtr)
            // Once replace_pull returns, the previous pull must NEVER run again.
            currentRetiredFlag?.value = true
            if let oldPtr {
                Unmanaged<TestPullBox>.fromOpaque(oldPtr).release()
            }
            currentRetiredFlag = nextFlag
            if i % 20 == 0 {
                usleep(200)
            }
        }

        // Ensure the background render thread actually invoked at least one installed pull
        // even if preempted during the 400-swap loop on a slow machine.
        if totalPullCalls.value == 0 {
            let retired = AtomicFlag()
            let box = TestPullBox { ptr, frames, _, ch in
                if retired.value { postRetirementCalls.increment() }
                totalPullCalls.increment()
                ptr[0] = 1
                ptr[frames * ch - 1] = 1
            }
            let oldPtr = mic_output_rt_replace_pull(rt, Unmanaged.passRetained(box).toOpaque())
            currentRetiredFlag?.value = true
            if let oldPtr { Unmanaged<TestPullBox>.fromOpaque(oldPtr).release() }
            currentRetiredFlag = retired
            let deadline = Date().addingTimeInterval(15.0)
            while totalPullCalls.value == 0 && Date() < deadline {
                usleep(1_000)
            }
        }

        let lastOld = mic_output_rt_replace_pull(rt, nil)
        currentRetiredFlag?.value = true
        if let lastOld {
            Unmanaged<TestPullBox>.fromOpaque(lastOld).release()
        }

        stopRendering.value = true
        XCTAssertEqual(renderDone.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(postRetirementCalls.value, 0, "Retired pull was invoked after replacePull returned")
        XCTAssertGreaterThan(totalPullCalls.value, 0)
    }

    func testDrainTickHonorsEnableFlagAndUpdatesStats() {
        guard let rt = mic_output_rt_state_create(48_000, 2, 1024, testTrampoline) else {
            return XCTFail("Failed to create RT state")
        }
        defer {
            if let old = mic_output_rt_replace_pull(rt, nil) {
                Unmanaged<TestPullBox>.fromOpaque(old).release()
            }
            mic_output_rt_state_destroy(rt)
        }

        let calls = AtomicInt()
        let box = TestPullBox { ptr, frames, _, ch in
            calls.increment()
            for i in 0..<(frames * ch) { ptr[i] = 8192 }
        }
        _ = mic_output_rt_replace_pull(rt, Unmanaged.passRetained(box).toOpaque())

        // Disabled -> should not call pull.
        XCTAssertFalse(mic_output_rt_drain_tick(rt, 480))
        XCTAssertEqual(calls.value, 0)

        mic_output_rt_set_drain_enabled(rt, true)
        XCTAssertTrue(mic_output_rt_drain_tick(rt, 480))
        XCTAssertEqual(calls.value, 1)

        let snap = mic_output_rt_snapshot(rt)
        XCTAssertEqual(snap.drainCallbackCount, 1)
        XCTAssertEqual(snap.totalFramesDrained, 480)
        XCTAssertGreaterThan(snap.levelDBFS, -20.0)

        // Generation-checked drain tick must ignore stale or zero generations.
        mic_output_rt_set_drain_generation(rt, 42)
        XCTAssertFalse(mic_output_rt_drain_tick_for_generation(rt, 480, 0))
        XCTAssertFalse(mic_output_rt_drain_tick_for_generation(rt, 480, 41))
        XCTAssertEqual(calls.value, 1)

        XCTAssertTrue(mic_output_rt_drain_tick_for_generation(rt, 480, 42))
        XCTAssertEqual(calls.value, 2)

        mic_output_rt_set_drain_generation(rt, 0)
        XCTAssertFalse(mic_output_rt_drain_tick_for_generation(rt, 480, 42))
        XCTAssertEqual(calls.value, 2)
    }
}
