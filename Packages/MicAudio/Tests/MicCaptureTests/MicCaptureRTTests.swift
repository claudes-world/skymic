// SPDX-License-Identifier: MIT

import AudioToolbox
import AVFoundation
import CMicCaptureRT
import Darwin
import XCTest
@testable import MicCapture
import MicLinkCore

final class MicCaptureRTTests: XCTestCase {
    func testLevelMeasuredBeforeMuteAndSamplesZeroedWhenMuted() throws {
        guard let rt = mic_rt_state_create(1024, nil) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        var samples = [Int16](repeating: 16_384, count: 480) // -6.02 dBFS DC signal
        mic_rt_set_muted(rt, true)
        samples.withUnsafeMutableBufferPointer { buf in
            mic_rt_process_samples(rt, buf.baseAddress!, UInt32(buf.count), 1, 1_000_000_000)
        }

        // Level must reflect pre-mute signal (~ -6 dBFS), NOT -120 dBFS silence.
        let level = mic_rt_level_dbfs(rt)
        XCTAssertEqual(level, -6.02, accuracy: 0.2)

        // Samples must be zeroed in place by mute.
        XCTAssertTrue(samples.allSatisfy { $0 == 0 })

        // Muted callbacks must NOT count as unmuted exact-zero silence,
        // and MUST accumulate muted audio duration separately.
        let snap = mic_rt_snapshot(rt)
        XCTAssertEqual(snap.exactZeroUnmutedCallbacks, 0)
        XCTAssertEqual(snap.totalExactZeroUnmutedNs, 0)
        XCTAssertGreaterThan(snap.mutedAudioNs, 0)
    }

    func testUnmutedSamplesPassThroughUnmodified() throws {
        guard let rt = mic_rt_state_create(1024, nil) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        var samples: [Int16] = (0..<480).map { Int16(($0 % 2 == 0) ? 1000 : -1000) }
        let expected = samples
        mic_rt_set_muted(rt, false)
        samples.withUnsafeMutableBufferPointer { buf in
            mic_rt_process_samples(rt, buf.baseAddress!, UInt32(buf.count), 42, 2_000_000_000)
        }

        XCTAssertEqual(samples, expected)
        XCTAssertGreaterThan(mic_rt_level_dbfs(rt), -40.0)
        let snap = mic_rt_snapshot(rt)
        XCTAssertEqual(snap.exactZeroUnmutedCallbacks, 0)
        XCTAssertEqual(snap.totalExactZeroUnmutedNs, 0)
        XCTAssertEqual(snap.firstCallbackNs, 2_000_000_000)
        XCTAssertEqual(snap.lastCallbackNs, 2_000_000_000)
    }

    func testRealTimeGapCountingAndPerRateCallbackSizeBuckets() throws {
        guard let rt = mic_rt_state_create(2048, nil) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        XCTAssertTrue(mic_rt_set_format(rt, 48_000, 1))
        let sizes: [Int] = [512, 512, 256, 512, 1024, 512]
        let timestampsNs: [UInt64] = [
            1_000_000_000, // t = 1.000s (first callback)
            1_010_666_667, // +10.67 ms (512 frames @ 48 kHz)
            2_010_666_667, // +1.000s (exact boundary -> NOT over 1s)
            3_510_666_667, // +1.500s (over 1s -> #1)
            3_521_333_334, // +10.67 ms
            6_021_333_334, // +2.500s (over 1s -> #2, longest)
        ]

        for (index, (size, ts)) in zip(sizes, timestampsNs).enumerated() {
            var samples = [Int16](repeating: 200, count: size)
            samples.withUnsafeMutableBufferPointer { buf in
                mic_rt_process_samples(rt, buf.baseAddress!, UInt32(buf.count), UInt64(index), ts)
            }
        }

        // Switch sample rate to 44,100 Hz and push two 512-frame callbacks -> must create a separate bucket.
        XCTAssertTrue(mic_rt_set_format(rt, 44_100, 1))
        var s512 = [Int16](repeating: 200, count: 512)
        s512.withUnsafeMutableBufferPointer { buf in
            mic_rt_process_samples(rt, buf.baseAddress!, 512, 10, 6_032_943_310)
            mic_rt_process_samples(rt, buf.baseAddress!, 512, 11, 6_044_553_287)
        }

        let snap = mic_rt_snapshot(rt)
        XCTAssertEqual(snap.callbackCount, 8)
        XCTAssertEqual(snap.firstCallbackNs, 1_000_000_000)
        XCTAssertEqual(snap.lastCallbackNs, 6_044_553_287)
        XCTAssertEqual(snap.gapsOver1sCount, 2)
        XCTAssertEqual(snap.longestGapNs, 2_500_000_000)
        XCTAssertEqual(snap.minFrameCount, 256)
        XCTAssertEqual(snap.maxFrameCount, 1024)
        XCTAssertEqual(snap.lastFrameCount, 512)
        XCTAssertEqual(snap.totalFrames, sizes.reduce(UInt64(0)) { $0 + UInt64($1) } + 1024)
        // 3 sizes at 48 kHz (512, 256, 1024) + 1 bucket for 512 @ 44.1 kHz = 4 buckets.
        XCTAssertEqual(snap.bucketCount, 4)
        XCTAssertEqual(snap.overflowFrameSizeCount, 0)

        // Rendered audio duration must accurately sum each rate's contribution.
        let expectedRenderedSec = (Double(sizes.reduce(0, +)) / 48_000.0) + (1024.0 / 44_100.0)
        XCTAssertEqual(Double(snap.renderedAudioNs) / 1e9, expectedRenderedSec, accuracy: 0.001)
    }

    func testExactZeroUnmutedDurationAndExactOneSecondBoundaryAndOutageBreak() throws {
        guard let rt = mic_rt_state_create(1024, nil) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        XCTAssertTrue(mic_rt_set_format(rt, 48_000, 1))
        var zeroSamples = [Int16](repeating: 0, count: 480) // 10 ms per callback
        var liveSamples = [Int16](repeating: 15, count: 480)

        var nowNs: UInt64 = 1_000_000_000

        // 150 callbacks (1.5 s) of exact zero while MUTED -> must NOT count.
        mic_rt_set_muted(rt, true)
        for i in 0..<150 {
            zeroSamples.withUnsafeMutableBufferPointer { buf in
                mic_rt_process_samples(rt, buf.baseAddress!, 480, UInt64(i), nowNs)
            }
            nowNs += 10_000_000
        }
        var snap = mic_rt_snapshot(rt)
        XCTAssertEqual(snap.exactZeroUnmutedCallbacks, 0)
        XCTAssertEqual(snap.totalExactZeroUnmutedNs, 0)
        XCTAssertEqual(snap.exactZeroRunsOver1sCount, 0)

        // Exactly 1.000 s (100 * 480 = 48,000 frames @ 48 kHz) while unmuted -> NOT strictly > 1 s!
        mic_rt_set_muted(rt, false)
        for i in 0..<100 {
            zeroSamples.withUnsafeMutableBufferPointer { buf in
                mic_rt_process_samples(rt, buf.baseAddress!, 480, UInt64(500 + i), nowNs)
            }
            nowNs += 10_000_000
        }
        snap = mic_rt_snapshot(rt)
        XCTAssertEqual(snap.exactZeroRunsOver1sCount, 0, "Exact 1.0s (48000 frames @ 48kHz) must not trip >1s fault")
        XCTAssertEqual(Double(snap.longestExactZeroUnmutedRunNs) / 1e9, 1.0, accuracy: 0.001)

        // Non-zero breaks the run.
        liveSamples.withUnsafeMutableBufferPointer { buf in
            mic_rt_process_samples(rt, buf.baseAddress!, 480, 700, nowNs)
        }
        nowNs += 10_000_000

        // Two 0.6s zero runs separated by unit detach (interruption/restart) must NOT merge into a 1.2s fault!
        for i in 0..<60 {
            zeroSamples.withUnsafeMutableBufferPointer { buf in
                mic_rt_process_samples(rt, buf.baseAddress!, 480, UInt64(800 + i), nowNs)
            }
            nowNs += 10_000_000
        }
        mic_rt_detach_unit(rt)
        nowNs += 500_000_000 // 0.5 s gap during interruption
        for i in 0..<60 {
            zeroSamples.withUnsafeMutableBufferPointer { buf in
                mic_rt_process_samples(rt, buf.baseAddress!, 480, UInt64(900 + i), nowNs)
            }
            nowNs += 10_000_000
        }
        snap = mic_rt_snapshot(rt)
        XCTAssertEqual(snap.exactZeroRunsOver1sCount, 0, "Two 600ms zero runs separated by detach must not merge")
        XCTAssertEqual(Double(snap.longestExactZeroUnmutedRunNs) / 1e9, 1.0, accuracy: 0.001)
        // Gap history must be preserved across unit detach.
        XCTAssertGreaterThanOrEqual(snap.longestGapNs, 500_000_000)

        // Non-zero, then 120 callbacks (1.2 s) continuous exact zero -> MUST flag fault.
        liveSamples.withUnsafeMutableBufferPointer { buf in
            mic_rt_process_samples(rt, buf.baseAddress!, 480, 999, nowNs)
        }
        nowNs += 10_000_000
        for i in 0..<120 {
            zeroSamples.withUnsafeMutableBufferPointer { buf in
                mic_rt_process_samples(rt, buf.baseAddress!, 480, UInt64(1000 + i), nowNs)
            }
            nowNs += 10_000_000
        }
        snap = mic_rt_snapshot(rt)
        XCTAssertEqual(Double(snap.longestExactZeroUnmutedRunNs) / 1e9, 1.2, accuracy: 0.01)
        XCTAssertEqual(Double(snap.currentExactZeroUnmutedRunNs) / 1e9, 1.2, accuracy: 0.01)
        XCTAssertEqual(snap.exactZeroRunsOver1sCount, 1)

        // Render error breaks current zero run and records error metadata.
        mic_rt_record_render_error(rt, -10863, 0, nowNs)
        snap = mic_rt_snapshot(rt)
        XCTAssertEqual(snap.currentExactZeroUnmutedRunNs, 0)
        XCTAssertEqual(snap.renderErrorCount, 1)
        XCTAssertEqual(snap.lastRenderError, -10863)
        XCTAssertEqual(snap.lastRenderErrorNs, nowNs)
    }

    func testResizeBufferOffAudioThreadAndOversizedRejection() throws {
        guard let rt = mic_rt_state_create(1024, nil) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        XCTAssertEqual(mic_rt_buffer_capacity_frames(rt), 1024)
        mic_rt_record_render_error(rt, kAudioUnitErr_TooManyFramesToProcess, 2048, 5_000_000_000)
        var snap = mic_rt_snapshot(rt)
        XCTAssertEqual(snap.oversizedBufferCount, 1)
        XCTAssertEqual(snap.lastRejectedFrameCount, 2048)

        XCTAssertTrue(mic_rt_resize_buffer(rt, 4096))
        XCTAssertEqual(mic_rt_buffer_capacity_frames(rt), 4096)
        snap = mic_rt_snapshot(rt)
        XCTAssertEqual(snap.bufferCapacityFrames, 4096)
    }

    func testSilentOutputCallbackZeroesBufferSetsSilenceFlagAndIncrementsCounter() throws {
        guard let rt = mic_rt_state_create(1024, nil) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        var buffer = [Int16](repeating: 12_345, count: 512)
        var actionFlags: AudioUnitRenderActionFlags = []
        var timeStamp = AudioTimeStamp()

        let status: OSStatus = buffer.withUnsafeMutableBytes { rawBuf in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(rawBuf.count),
                    mData: rawBuf.baseAddress
                )
            )
            return mic_rt_silent_output_callback(
                UnsafeMutableRawPointer(rt),
                &actionFlags,
                &timeStamp,
                0,
                512,
                &abl
            )
        }

        XCTAssertEqual(status, noErr)
        XCTAssertTrue(buffer.allSatisfy { $0 == 0 })
        XCTAssertTrue(actionFlags.contains(.unitRenderAction_OutputIsSilence))
        XCTAssertEqual(mic_rt_snapshot(rt).silentOutputCallbackCount, 1)
    }

    func testAudioSessionCategoryGuardReturnsTypedOutcomesAndBoundsRepairs() throws {
        let controller = AudioSessionController()
        let session = AVAudioSession.sharedInstance()

        for vpMode in [VoiceProcessing.off, VoiceProcessing.on] {
            let settings = CaptureSettings(voiceProcessing: vpMode, bluetoothMic: false)
            let result = try controller.configure(settings: settings, activate: false, now: 1.0)
            XCTAssertEqual(result.voiceProcessingActive, vpMode == .on)

            let snap = controller.snapshot(trigger: "Test (\(vpMode.rawValue))")
            XCTAssertEqual(snap.category, "playAndRecord")
            XCTAssertEqual(snap.mode, vpMode == .on ? "voiceChat" : "default")
            XCTAssertTrue(snap.options.contains("mixWithOthers"))
            XCTAssertTrue(snap.options.contains("defaultToSpeaker"))
            XCTAssertTrue(snap.options.contains("allowBluetoothA2DP"))

            // Must NOT false-positive even when `.voiceChat` adds `.allowBluetoothHFP`.
            XCTAssertEqual(
                controller.guardCategory(settings: settings, voiceProcessingActive: result.voiceProcessingActive, now: 2.0),
                .unchanged,
                "Category guard must stay unchanged when session matches expected configuration for \(vpMode.rawValue)"
            )

            // Simulate external code stripping `.mixWithOthers` or changing category.
            try session.setCategory(.playback, mode: .default, options: [])
            XCTAssertEqual(
                controller.guardCategory(settings: settings, voiceProcessingActive: result.voiceProcessingActive, now: 3.0),
                .repaired,
                "Category guard must repair category drift and confirm via readback"
            )
            XCTAssertEqual(session.category, .playAndRecord)
            XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))

            // Once reapplied, guard must stay quiet again.
            XCTAssertEqual(
                controller.guardCategory(settings: settings, voiceProcessingActive: result.voiceProcessingActive, now: 4.0),
                .unchanged
            )
        }
    }

    func testRemoteIOAndVoiceProcessingIOBusConfigurationAndReadback() throws {
        guard let rt = mic_rt_state_create(AudioUnitRunner.maxFramesPerSlice, nil) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        let runner = AudioUnitRunner()

        // RemoteIO (Voice Processing Off): input enabled, output disabled, 48 kHz mono Int16.
        let remoteReport = try runner.validateConfiguration(
            useVoiceProcessing: false,
            sampleRate: 48_000,
            rtState: rt
        )
        XCTAssertFalse(remoteReport.useVoiceProcessing)
        XCTAssertTrue(remoteReport.inputBusEnabled)
        XCTAssertFalse(remoteReport.outputBusEnabled)
        XCTAssertFalse(remoteReport.outputSilentRenderConfigured)
        XCTAssertEqual(remoteReport.inputClientSampleRate, 48_000, accuracy: 1.0)
        XCTAssertEqual(remoteReport.inputClientChannels, 1)
        let validatedRemote = try AudioUnitRunner.validatePostInitInputFormat(
            status: remoteReport.inputClientFormatStatus,
            byteSize: remoteReport.inputClientFormatByteSize,
            format: remoteReport.inputClientFormat
        )
        XCTAssertEqual(validatedRemote, PCMFormat(sampleRate: 48_000, channels: 1))
        XCTAssertEqual(remoteReport.maxFramesPerSliceSetStatus, noErr)
        XCTAssertNotNil(remoteReport.effectiveMaxFramesPerSlice)

        // VoiceProcessingIO (Voice Processing On): input enabled, output bus 0 enabled with silent
        // output render callback + matching format, bypass == 0, uplink mute == 0, ducking status recorded.
        let vpioReport = try runner.validateConfiguration(
            useVoiceProcessing: true,
            sampleRate: 48_000,
            rtState: rt
        )
        XCTAssertTrue(vpioReport.useVoiceProcessing)
        XCTAssertTrue(vpioReport.inputBusEnabled)
        XCTAssertTrue(vpioReport.outputBusEnabled)
        XCTAssertTrue(vpioReport.outputSilentRenderConfigured)
        XCTAssertEqual(vpioReport.inputClientSampleRate, 48_000, accuracy: 1.0)
        XCTAssertEqual(vpioReport.inputClientChannels, 1)
        let validatedVPIO = try AudioUnitRunner.validatePostInitInputFormat(
            status: vpioReport.inputClientFormatStatus,
            byteSize: vpioReport.inputClientFormatByteSize,
            format: vpioReport.inputClientFormat
        )
        XCTAssertEqual(validatedVPIO, PCMFormat(sampleRate: 48_000, channels: 1))
        XCTAssertEqual(vpioReport.outputClientSampleRate ?? 0, 48_000, accuracy: 1.0)
        XCTAssertEqual(vpioReport.outputClientChannels, 1)
        XCTAssertEqual(vpioReport.bypassVoiceProcessing, 0)
        XCTAssertEqual(vpioReport.muteUplinkSetStatus, noErr)
        XCTAssertNotNil(vpioReport.duckingSetStatus)
        if let readback = vpioReport.muteUplinkReadback {
            XCTAssertEqual(readback, 0)
        }
        // Diagnostics must distinguish configured vs observed silent output callbacks (0 before running).
        let diag = vpioReport.toDiagnostics(silentOutputCallbackCount: 0)
        XCTAssertTrue(diag.silentOutputConfigured)
        XCTAssertEqual(diag.silentOutputCallbackCount, 0)
        XCTAssertTrue(diag.silentOutputSummary.contains("0 callbacks observed"))
    }

    func testCLevelReplaceSinkContextQuiescesUnderConcurrentStress() throws {
        // Directly tests the C lock-free dual-slot quiescence layer with 5,000 replacements across
        // 2 concurrent control threads and 1 audio thread, freeing each returned pointer
        // immediately after mic_rt_replace_sink_context returns (any UAF or race triggers a crash/poison failure).
        final class RawSinkBox {
            let lock = NSLock()
            let isReplacement: Bool
            var onFirstCall: (() -> Void)?
            var retired = false
            var inFlight = 0
            var violations = 0
            var calls = 0

            init(isReplacement: Bool, onFirstCall: (() -> Void)? = nil) {
                self.isReplacement = isReplacement
                self.onFirstCall = onFirstCall
            }
        }

        let trampoline: MicRTSinkTrampoline = { ctx, _, _, _, _, _ in
            let box = Unmanaged<RawSinkBox>.fromOpaque(ctx).takeUnretainedValue()
            box.lock.lock()
            box.calls += 1
            box.inFlight += 1
            if box.retired { box.violations += 1 }
            let firstSignal = box.onFirstCall
            box.onFirstCall = nil
            box.lock.unlock()

            firstSignal?()

            box.lock.lock()
            box.inFlight -= 1
            if box.retired { box.violations += 1 }
            box.lock.unlock()
        }

        guard let rt = mic_rt_state_create(512, trampoline) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        let stopLock = NSLock()
        var shouldStop = false
        let statsLock = NSLock()
        var totalViolations = 0
        var totalCallbacks = 0
        var totalTrampolineEntries = 0
        var replacementTrampolineEntries = 0
        var invokedReplacementContexts = 0

        let retireBox: (UnsafeMutableRawPointer) -> Void = { ptr in
            let box = Unmanaged<RawSinkBox>.fromOpaque(ptr).takeRetainedValue()
            box.lock.lock()
            box.retired = true
            let bad = box.inFlight + box.violations
            let calls = box.calls
            let isReplacement = box.isReplacement
            box.lock.unlock()

            statsLock.lock()
            totalViolations += bad
            totalTrampolineEntries += calls
            if isReplacement {
                replacementTrampolineEntries += calls
                if calls > 0 {
                    invokedReplacementContexts += 1
                }
            }
            statsLock.unlock()
        }

        // Prime with an initial sink and wait for an observed trampoline invocation before
        // starting concurrent replacements so writers never finish before audio delivery starts.
        let firstSinkInvoked = DispatchSemaphore(value: 0)
        let primingBox = RawSinkBox(isReplacement: false) {
            firstSinkInvoked.signal()
        }
        XCTAssertNil(mic_rt_replace_sink_context(rt, Unmanaged.passRetained(primingBox).toOpaque()))

        // Single audio thread (matching Core Audio's single IO thread invariant for metrics)
        // racing against 2 concurrent control threads executing 5,000 total sink replacements.
        let audioGroup = DispatchGroup()
        audioGroup.enter()
        let audioThread = Thread {
            var samples = [Int16](repeating: 300, count: 128)
            var hostTime: UInt64 = 1
            while true {
                stopLock.lock()
                let done = shouldStop
                stopLock.unlock()
                if done { break }
                samples.withUnsafeMutableBufferPointer { buf in
                    mic_rt_process_samples(rt, buf.baseAddress!, 128, hostTime, hostTime * 1_000_000)
                }
                hostTime &+= 1
                statsLock.lock()
                totalCallbacks += 1
                statsLock.unlock()
            }
            audioGroup.leave()
        }
        audioThread.start()

        defer {
            stopLock.lock()
            shouldStop = true
            stopLock.unlock()
            _ = audioGroup.wait(timeout: .now() + 30.0)
            if let remainingPtr = mic_rt_replace_sink_context(rt, nil) {
                retireBox(remainingPtr)
            }
        }

        XCTAssertEqual(
            firstSinkInvoked.wait(timeout: .now() + 30.0),
            .success,
            "Audio thread must invoke the priming sink trampoline before concurrent replacements start"
        )

        let writerGroup = DispatchGroup()
        for writerIdx in 0..<2 {
            writerGroup.enter()
            let t = Thread {
                for i in 0..<2_500 {
                    let nextPtr: UnsafeMutableRawPointer? = (i % 9 == 0)
                        ? nil
                        : Unmanaged.passRetained(RawSinkBox(isReplacement: true)).toOpaque()
                    if let prevPtr = mic_rt_replace_sink_context(rt, nextPtr) {
                        retireBox(prevPtr)
                    }
                    if i % 256 == 0 {
                        sched_yield()
                    }
                }
                if writerIdx == 0 {
                    // Keep a replacement sink installed until the audio thread has actually executed
                    // at least one replacement context and >= 1,000 callbacks (prevents preemption flake).
                    let holdPtr = Unmanaged.passRetained(RawSinkBox(isReplacement: true)).toOpaque()
                    if let prevPtr = mic_rt_replace_sink_context(rt, holdPtr) {
                        retireBox(prevPtr)
                    }
                    let deadline = Date().addingTimeInterval(30.0)
                    while Date() < deadline {
                        statsLock.lock()
                        let done = totalCallbacks > 1_000 && replacementTrampolineEntries > 0 && invokedReplacementContexts > 0
                        statsLock.unlock()
                        if done { break }
                        usleep(1_000)
                    }
                }
                writerGroup.leave()
            }
            t.start()
        }

        XCTAssertEqual(writerGroup.wait(timeout: .now() + 30.0), .success)
        if let lastPtr = mic_rt_replace_sink_context(rt, nil) {
            retireBox(lastPtr)
        }

        stopLock.lock()
        shouldStop = true
        stopLock.unlock()
        XCTAssertEqual(audioGroup.wait(timeout: .now() + 30.0), .success)

        statsLock.lock()
        let finalViolations = totalViolations
        let finalCallbacks = totalCallbacks
        let finalTrampolineEntries = totalTrampolineEntries
        let finalReplacementEntries = replacementTrampolineEntries
        let finalInvokedReplacementContexts = invokedReplacementContexts
        statsLock.unlock()

        XCTAssertGreaterThan(finalCallbacks, 1_000)
        XCTAssertGreaterThan(finalTrampolineEntries, 0, "Trampoline must actually be invoked on installed sinks")
        XCTAssertGreaterThan(finalReplacementEntries, 0, "Nonzero sink deliveries must occur during concurrent replacement")
        XCTAssertGreaterThan(finalInvokedReplacementContexts, 0, "Replaced sink contexts must receive deliveries")
        XCTAssertEqual(finalViolations, 0, "C-level replaceSinkContext must never invoke or leave in-flight callbacks on returned context")
    }

    func testCMicCaptureRTEnforcesMonoAndPreservesFormatOnRejectedMultichannel() throws {
        final class DeliveryRecorder {
            let lock = NSLock()
            var rates: [Double] = []
            var channels: [Int32] = []
        }

        let trampoline: MicRTSinkTrampoline = { ctx, _, _, rate, ch, _ in
            let rec = Unmanaged<DeliveryRecorder>.fromOpaque(ctx).takeUnretainedValue()
            rec.lock.lock()
            rec.rates.append(rate)
            rec.channels.append(ch)
            rec.lock.unlock()
        }

        guard let rt = mic_rt_state_create(256, trampoline) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        let recorder = DeliveryRecorder()
        let boxPtr = Unmanaged.passRetained(recorder).toOpaque()
        _ = mic_rt_replace_sink_context(rt, boxPtr)
        defer {
            if let prev = mic_rt_replace_sink_context(rt, nil) {
                Unmanaged<DeliveryRecorder>.fromOpaque(prev).release()
            }
        }

        XCTAssertTrue(mic_rt_set_format(rt, 48_000.0, 1))
        var samples = [Int16](repeating: 1_000, count: 128)
        samples.withUnsafeMutableBufferPointer { buf in
            mic_rt_process_samples(rt, buf.baseAddress!, 128, 1, 1_000_000_000)
        }

        // Attempting to install multichannel or invalid sample rates must be rejected without
        // mutating the active mono format or allowing multichannel channel counts into the runtime.
        XCTAssertFalse(mic_rt_set_format(rt, 44_100.0, 2))
        var afterStereo = [Int16](repeating: 1_500, count: 128)
        afterStereo.withUnsafeMutableBufferPointer { buf in
            mic_rt_process_samples(rt, buf.baseAddress!, 128, 2, 1_005_000_000)
        }

        XCTAssertFalse(mic_rt_set_format(rt, 0.0, 1))
        XCTAssertFalse(mic_rt_set_format(rt, Double.nan, 1))
        XCTAssertFalse(mic_rt_set_format(rt, -48_000.0, 1))
        let fakeUnit = AudioUnit(bitPattern: 0x3000)!
        XCTAssertFalse(mic_rt_attach_unit(rt, fakeUnit, 48_000.0, 2))
        XCTAssertFalse(mic_rt_attach_unit(rt, fakeUnit, 0.0, 1))

        mic_rt_set_muted(rt, true)
        var mutedSamples = [Int16](repeating: 2_500, count: 128)
        mutedSamples.withUnsafeMutableBufferPointer { buf in
            mic_rt_process_samples(rt, buf.baseAddress!, 128, 3, 1_010_000_000)
        }

        XCTAssertTrue(mutedSamples.allSatisfy { $0 == 0 }, "Muted mono buffer must be completely zeroed")
        recorder.lock.lock()
        let rates = recorder.rates
        let channels = recorder.channels
        recorder.lock.unlock()

        XCTAssertEqual(rates, [48_000.0, 48_000.0, 48_000.0], "Rejected format changes must not alter runtime sample rate")
        XCTAssertEqual(channels, [1, 1, 1], "Runtime must never accept or deliver non-mono channel counts")
        XCTAssertFalse(mic_rt_resize_buffer(rt, UInt32.max), "Overflowing buffer capacity must be rejected")
    }

    // MARK: - M3: Pre-render monotonic hostTime fallback when Core Audio omits hostTime

    private final class M3RenderTestState: @unchecked Sendable {
        static let shared = M3RenderTestState()
        let lock = NSLock()
        var insideRenderHostTime: UInt64 = 0
        var openingHostTime: UInt64 = 0
        var delayAfterOpenUs: UInt32 = 0
        var fillValue: Int16 = -7777
    }

    private static let m3TestRenderProc: MicRTRenderProc = { _, _, _, _, frameCount, ioData in
        let st = M3RenderTestState.shared
        let insideHT = mach_absolute_time()
        st.lock.lock()
        st.insideRenderHostTime = insideHT
        let delayUs = st.delayAfterOpenUs
        let fill = st.fillValue
        st.lock.unlock()
        if let raw = ioData.pointee.mBuffers.mData {
            let ptr = raw.assumingMemoryBound(to: Int16.self)
            for i in 0..<Int(frameCount) { ptr[i] = fill }
        }
        if delayUs > 0 {
            let sleepAtLeastUs: (UInt32) -> Void = { targetUs in
                var tb = mach_timebase_info_data_t()
                mach_timebase_info(&tb)
                let start = mach_absolute_time()
                let targetNs = UInt64(targetUs) * 1_000
                while true {
                    let elapsedNs = (mach_absolute_time() &- start) * UInt64(tb.numer) / UInt64(max(1, tb.denom))
                    if elapsedNs >= targetNs { break }
                    let remUs = UInt32(min(UInt64(targetUs), (targetNs - elapsedNs + 999) / 1_000))
                    usleep(max(100, remUs))
                }
            }
            sleepAtLeastUs(2_000)
            let openHT = mach_absolute_time()
            st.lock.lock()
            st.openingHostTime = openHT
            st.lock.unlock()
            sleepAtLeastUs(delayUs)
        }
        return noErr
    }

    func testM3InputCallbackCapturesPreRenderMonotonicHostTimeWhenCoreAudioOmitsTimestamp() throws {
        final class HostTimeRecorder {
            let lock = NSLock()
            var hostTimes: [UInt64] = []
            var firstSamples: [Int16] = []
        }

        let trampoline: MicRTSinkTrampoline = { ctx, samples, frames, _, _, hostTime in
            let rec = Unmanaged<HostTimeRecorder>.fromOpaque(ctx).takeUnretainedValue()
            rec.lock.lock()
            rec.hostTimes.append(hostTime)
            rec.firstSamples.append(frames > 0 ? samples[0] : 0)
            rec.lock.unlock()
        }

        guard let rt = mic_rt_state_create(1024, trampoline) else {
            XCTFail("Failed to create MicRTState")
            return
        }
        defer { mic_rt_state_destroy(rt) }

        let fakeUnit = AudioUnit(bitPattern: 0x4000)!
        XCTAssertTrue(mic_rt_attach_unit(rt, fakeUnit, 48_000.0, 1))
        mic_rt_set_render_proc_for_testing(rt, Self.m3TestRenderProc)
        defer { mic_rt_set_render_proc_for_testing(rt, nil) }

        let recorder = HostTimeRecorder()
        let ctxPtr = Unmanaged.passRetained(recorder).toOpaque()
        _ = mic_rt_replace_sink_context(rt, ctxPtr)
        defer {
            if let prev = mic_rt_replace_sink_context(rt, nil) {
                Unmanaged<HostTimeRecorder>.fromOpaque(prev).release()
            }
        }

        // 1. Callback WITHOUT Core Audio host time that renders before opening and delivers >20 ms after it.
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let ticksToMs: (UInt64) -> Double = { Double($0) * Double(tb.numer) / Double(tb.denom) / 1_000_000.0 }

        M3RenderTestState.shared.lock.lock()
        M3RenderTestState.shared.insideRenderHostTime = 0
        M3RenderTestState.shared.openingHostTime = 0
        M3RenderTestState.shared.delayAfterOpenUs = 28_000 // > 20 ms after opening!
        M3RenderTestState.shared.fillValue = -7777
        M3RenderTestState.shared.lock.unlock()

        var flags: AudioUnitRenderActionFlags = []
        var untimestamped = AudioTimeStamp() // mFlags = 0 (no kAudioTimeStampHostTimeValid)
        let st1 = mic_rt_input_callback(UnsafeMutableRawPointer(rt), &flags, &untimestamped, 1, 480, nil)
        let deliveredAt = mach_absolute_time()
        XCTAssertEqual(st1, noErr)

        M3RenderTestState.shared.lock.lock()
        let insideHT1 = M3RenderTestState.shared.insideRenderHostTime
        let openingHT1 = M3RenderTestState.shared.openingHostTime
        M3RenderTestState.shared.delayAfterOpenUs = 0
        M3RenderTestState.shared.lock.unlock()

        XCTAssertGreaterThan(ticksToMs(deliveredAt - openingHT1), 20.0, "Delivery must occur >20 ms after opening")

        // 2. AudioTimeStamp with only sampleTimeValid (no hostTimeValid) -> fallback to pre-render mach_absolute_time().
        var sampleOnly = AudioTimeStamp()
        sampleOnly.mFlags = .sampleTimeValid
        sampleOnly.mSampleTime = 480
        let st2 = mic_rt_input_callback(UnsafeMutableRawPointer(rt), &flags, &sampleOnly, 1, 480, nil)
        XCTAssertEqual(st2, noErr)
        M3RenderTestState.shared.lock.lock()
        let insideHT2 = M3RenderTestState.shared.insideRenderHostTime
        M3RenderTestState.shared.lock.unlock()

        // 3. hostTimeValid flag set with mHostTime == 0 -> fallback to pre-render mach_absolute_time().
        var zeroValid = AudioTimeStamp()
        zeroValid.mFlags = .hostTimeValid
        zeroValid.mHostTime = 0
        let st3 = mic_rt_input_callback(UnsafeMutableRawPointer(rt), &flags, &zeroValid, 1, 480, nil)
        XCTAssertEqual(st3, noErr)
        M3RenderTestState.shared.lock.lock()
        let insideHT3 = M3RenderTestState.shared.insideRenderHostTime
        M3RenderTestState.shared.lock.unlock()

        // 4. Valid non-zero Core Audio hostTime -> passed through unchanged.
        var validTS = AudioTimeStamp()
        validTS.mFlags = .hostTimeValid
        validTS.mHostTime = 987_654_321
        let st4 = mic_rt_input_callback(UnsafeMutableRawPointer(rt), &flags, &validTS, 1, 480, nil)
        XCTAssertEqual(st4, noErr)

        recorder.lock.lock()
        let hostTimes = recorder.hostTimes
        let firstSamples = recorder.firstSamples
        recorder.lock.unlock()

        XCTAssertEqual(hostTimes.count, 4)
        XCTAssertEqual(firstSamples[0], -7777)
        XCTAssertNotEqual(hostTimes[0], 0, "M3: untimestamped callback must receive non-zero acquisition hostTime")
        XCTAssertLessThanOrEqual(hostTimes[0], insideHT1, "M3: fallback hostTime must be taken BEFORE AudioUnitRender")
        XCTAssertLessThan(hostTimes[0], openingHT1, "M3: delayed untimestamped callback must retain its pre-opening hostTime")
        XCTAssertNotEqual(hostTimes[1], 0)
        XCTAssertLessThanOrEqual(hostTimes[1], insideHT2)
        XCTAssertNotEqual(hostTimes[2], 0)
        XCTAssertLessThanOrEqual(hostTimes[2], insideHT3)
        XCTAssertEqual(hostTimes[3], 987_654_321, "M3: valid Core Audio hostTime must be preserved")
    }
}
