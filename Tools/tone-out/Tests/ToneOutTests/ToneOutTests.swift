// SPDX-License-Identifier: MIT

import AudioToolbox
import CToneOutRT
import Foundation
import MicLinkCore
import MicOutput
import os
import XCTest

@testable import ToneOutCore

private final class MockQuiescingLoopbackOutput: LoopbackOutput, @unchecked Sendable {
    var levelDBFS: Float { -120.0 }
    var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
    var onState: (@Sendable (UInt64, OutputState) -> Void)?

    private struct State: @unchecked Sendable {
        var pull: PlayoutPull?
        var stopLoop = false
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let renderQueue = DispatchQueue(label: "test.tone-out.mock-render", qos: .userInteractive)
    private let onReplaceNilCompleted: @Sendable () -> Void

    init(onReplaceNilCompleted: @escaping @Sendable () -> Void) {
        self.onReplaceNilCompleted = onReplaceNilCompleted
    }

    func replacePull(_ pull: PlayoutPull?) {
        if let pull {
            lock.withLock {
                $0.pull = pull
                $0.stopLoop = false
            }
            renderQueue.async { [weak self] in
                self?.runRenderLoop()
            }
        } else {
            lock.withLock {
                $0.stopLoop = true
                $0.pull = nil
            }
            // Mirrors MicOutput's quiescence guarantee: waits until the active pull callback exits.
            renderQueue.sync {}
            onReplaceNilCompleted()
        }
    }

    func setRunning(_ running: Bool, token: UInt64) {}

    private func runRenderLoop() {
        var scratch = [Int16](repeating: 0, count: 480 * 2)
        let format = PCMFormat(sampleRate: 48_000, channels: 2)
        while true {
            let pull: PlayoutPull? = lock.withLock { state in
                guard !state.stopLoop else { return nil }
                return state.pull
            }
            guard let pull else { return }
            scratch.withUnsafeMutableBufferPointer { buf in
                pull(buf.baseAddress!, 480, format)
            }
        }
    }
}

final class ToneOutTests: XCTestCase {
    // MARK: - channelRMSdBFS() must run strictly AFTER replacePull(nil) quiescence

    func testDetachAndMeasureCallsReplacePullNilBeforeReadingGeneratorAccumulators() {
        let generator = StereoToneGenerator(leftFreqHz: 440, rightFreqHz: 880, amplitude: 0.25)

        struct SyncState {
            var inFlightFills = 0
            var concurrentReadDetected = false
            var replaceNilCompleted = false
            var order: [String] = []
        }

        let stateLock = OSAllocatedUnfairLock<SyncState>(initialState: SyncState())
        let firstFillEntered = DispatchSemaphore(value: 0)
        let signaledFirst = OSAllocatedUnfairLock<Bool>(initialState: false)

        generator.onFillEnter = {
            stateLock.withLock { $0.inFlightFills += 1 }
            let shouldSignal = signaledFirst.withLock { done -> Bool in
                if !done {
                    done = true
                    return true
                }
                return false
            }
            if shouldSignal {
                firstFillEntered.signal()
            }
            // Hold fill slightly open so any unquiesced concurrent read is caught deterministically.
            usleep(2_000)
        }
        generator.onFillExit = {
            stateLock.withLock { $0.inFlightFills -= 1 }
        }
        generator.onReadStats = {
            stateLock.withLock { st in
                st.order.append("readStats")
                if st.inFlightFills > 0 || !st.replaceNilCompleted {
                    st.concurrentReadDetected = true
                }
            }
        }

        let output = MockQuiescingLoopbackOutput {
            stateLock.withLock { st in
                st.replaceNilCompleted = true
                st.order.append("replacePullNil")
            }
        }

        output.replacePull { samples, frames, format in
            generator.fill(samples, frames: frames, format: format)
        }

        XCTAssertEqual(firstFillEntered.wait(timeout: .now() + 10), .success)

        // Safe sequence used by ToneOutRunner: quiesce FIRST, measure SECOND.
        let stats = ToneQuiescenceCollector.detachAndMeasure(output: output, generator: generator)

        let finalSync = stateLock.withLock { $0 }
        XCTAssertEqual(finalSync.order, ["replacePullNil", "readStats"])
        XCTAssertFalse(finalSync.concurrentReadDetected, "channelRMSdBFS() raced an in-flight pull callback")
        XCTAssertEqual(finalSync.inFlightFills, 0)
        XCTAssertGreaterThan(stats.frames, 0)
        XCTAssertEqual(stats.leftDBFS, -15.05, accuracy: 1.0)
        XCTAssertEqual(stats.rightDBFS, -15.05, accuracy: 1.0)
    }

    // MARK: - Post-conversion pitch & channel verification without mic permission

    func testAUConverterPostConversionVerificationPassesAtAllThreeRatesAndLiveSwitch() throws {
        let reports = try ConverterVerifier.verifyRatesAndLiveSwitch(
            rates: [44_100, 48_000, 96_000],
            liveSwitch: (48_000, 96_000),
            leftFreqHz: 440.0,
            rightFreqHz: 880.0,
            amplitude: 0.25,
            durationPerSegmentSeconds: 0.4
        )

        XCTAssertEqual(reports.count, 5)
        for report in reports {
            XCTAssertTrue(report.passed, "Expected PASS for \(report.summaryLine)")
            XCTAssertEqual(report.left.peakHz, 440.0, accuracy: 3.0, "Left pitch off in \(report.summaryLine)")
            XCTAssertEqual(report.right.peakHz, 880.0, accuracy: 5.0, "Right pitch off in \(report.summaryLine)")
            XCTAssertEqual(report.left.rmsDBFS, -15.05, accuracy: 1.5, "Left RMS off in \(report.summaryLine)")
            XCTAssertEqual(report.right.rmsDBFS, -15.05, accuracy: 1.5, "Right RMS off in \(report.summaryLine)")
            XCTAssertGreaterThan(report.left.tonePurity, 0.90)
            XCTAssertGreaterThan(report.right.tonePurity, 0.90)
        }
    }

    func testPostConversionVerificationFailsOnWrongPitchFrom44_1Vs48kHzMismatch() throws {
        // Simulate unresampled 44.1 kHz playback when client expects 48 kHz:
        // generator steps at 44.1 kHz while AUConverter clocks client stream at 48 kHz (+8.84% pitch shift).
        let gen = StereoToneGenerator(leftFreqHz: 440.0, rightFreqHz: 880.0, amplitude: 0.25)
        let report = try ConverterVerifier.renderAndVerify(
            label: "wrong-pitch-44.1-as-48",
            clientFormat: PCMFormat(sampleRate: 48_000, channels: 2),
            outputSampleRate: 44_100,
            durationSeconds: 0.4,
            pull: { samples, frames, _ in
                // Deliberate bug: generate using 44,100 Hz step for a 48,000 Hz stream!
                gen.fill(samples, frames: frames, format: PCMFormat(sampleRate: 44_100, channels: 2))
            },
            expectations: StereoSignalVerifier.Expectations(leftFreqHz: 440.0, rightFreqHz: 880.0)
        )

        XCTAssertFalse(report.passed, "Verifier MUST fail on 44.1/48 pitch shift: \(report.summaryLine)")
        XCTAssertTrue(report.failures.contains { $0.contains("left channel pitch mismatch") })
        XCTAssertTrue(report.failures.contains { $0.contains("right channel pitch mismatch") })
    }

    func testPostConversionVerificationFailsOnMissingLeftOrRightChannel() throws {
        let expectations = StereoSignalVerifier.Expectations(leftFreqHz: 440.0, rightFreqHz: 880.0)

        // Missing left channel (zeroed before conversion).
        do {
            let gen = StereoToneGenerator(leftFreqHz: 440.0, rightFreqHz: 880.0, amplitude: 0.25)
            let report = try ConverterVerifier.renderAndVerify(
                label: "missing-left",
                outputSampleRate: 96_000,
                durationSeconds: 0.4,
                pull: { samples, frames, format in
                    gen.fill(samples, frames: frames, format: format)
                    for i in 0..<frames {
                        samples[i * 2] = 0
                    }
                },
                expectations: expectations
            )
            XCTAssertFalse(report.passed, "Verifier MUST fail when left channel is silent/missing")
            XCTAssertTrue(report.failures.contains { $0.contains("left channel silent/missing") })
        }

        // Missing right channel (zeroed before conversion).
        do {
            let gen = StereoToneGenerator(leftFreqHz: 440.0, rightFreqHz: 880.0, amplitude: 0.25)
            let report = try ConverterVerifier.renderAndVerify(
                label: "missing-right",
                outputSampleRate: 44_100,
                durationSeconds: 0.4,
                pull: { samples, frames, format in
                    gen.fill(samples, frames: frames, format: format)
                    for i in 0..<frames {
                        samples[i * 2 + 1] = 0
                    }
                },
                expectations: expectations
            )
            XCTAssertFalse(report.passed, "Verifier MUST fail when right channel is silent/missing")
            XCTAssertTrue(report.failures.contains { $0.contains("right channel silent/missing") })
        }

        // Complete silence.
        do {
            let report = try ConverterVerifier.renderAndVerify(
                label: "all-silent",
                outputSampleRate: 48_000,
                durationSeconds: 0.4,
                pull: { samples, frames, format in
                    for i in 0..<(frames * format.channels) {
                        samples[i] = 0
                    }
                },
                expectations: expectations
            )
            XCTAssertFalse(report.passed, "Verifier MUST fail on complete silence")
            XCTAssertTrue(report.failures.contains { $0.contains("left channel silent/missing") })
            XCTAssertTrue(report.failures.contains { $0.contains("right channel silent/missing") })
        }
    }

    func testPostConversionVerificationFailsOnSwappedOrMonoDuplicatedChannels() throws {
        let expectations = StereoSignalVerifier.Expectations(leftFreqHz: 440.0, rightFreqHz: 880.0)

        // Swapped channels: Left=880 Hz, Right=440 Hz.
        do {
            let gen = StereoToneGenerator(leftFreqHz: 880.0, rightFreqHz: 440.0, amplitude: 0.25)
            let report = try ConverterVerifier.renderAndVerify(
                label: "swapped-channels",
                outputSampleRate: 48_000,
                durationSeconds: 0.4,
                pull: { samples, frames, format in
                    gen.fill(samples, frames: frames, format: format)
                },
                expectations: expectations
            )
            XCTAssertFalse(report.passed, "Verifier MUST fail on swapped channels: \(report.summaryLine)")
            XCTAssertTrue(report.failures.contains { $0.contains("left channel pitch mismatch") })
            XCTAssertTrue(report.failures.contains { $0.contains("right channel pitch mismatch") })
        }

        // Mono duplication: Left=440 Hz copied into Right.
        do {
            let gen = StereoToneGenerator(leftFreqHz: 440.0, rightFreqHz: 440.0, amplitude: 0.25)
            let report = try ConverterVerifier.renderAndVerify(
                label: "mono-duplicated",
                outputSampleRate: 96_000,
                durationSeconds: 0.4,
                pull: { samples, frames, format in
                    gen.fill(samples, frames: frames, format: format)
                },
                expectations: expectations
            )
            XCTAssertFalse(report.passed, "Verifier MUST fail when right channel duplicates left pitch")
            XCTAssertTrue(report.failures.contains { $0.contains("right channel pitch mismatch") })
        }
    }

    // MARK: - ToneOutLiveVerdict full combination matrix

    func testLiveVerdictWithoutReadbackReturnsSeparateExitCodeAndReadbackNotVerifiedMessage() {
        let verdict = ToneOutLiveVerdict.evaluate(
            allowMissing: false,
            deviceState: .running,
            boundUIDMatches: true,
            callbackCount: 150,
            renderErrorCount: 0,
            converterResult: .passed,
            readbackEnabled: false,
            readbackPassed: false
        )
        XCTAssertEqual(verdict.exitCode, ToneOutExitCode.readbackNotVerified)
        XCTAssertNotEqual(verdict.exitCode, 0)
        XCTAssertNotEqual(verdict.exitCode, 1)
        XCTAssertNotEqual(verdict.exitCode, 2)
        XCTAssertEqual(verdict.converterStatusLine, "pass")
        XCTAssertTrue(verdict.readbackStatusLine.contains("read-back not verified"))
        XCTAssertTrue(verdict.verificationStatusLine.contains("read-back not verified"))
    }

    func testLiveVerdictRequiresPassingReadbackForExitZeroAndFailsClosedOnErrors() {
        let fullPass = ToneOutLiveVerdict.evaluate(
            allowMissing: false,
            deviceState: .running,
            boundUIDMatches: true,
            callbackCount: 150,
            renderErrorCount: 0,
            converterResult: .passed,
            readbackEnabled: true,
            readbackPassed: true
        )
        XCTAssertEqual(fullPass.exitCode, 0)
        XCTAssertEqual(fullPass.converterStatusLine, "pass")
        XCTAssertEqual(fullPass.readbackStatusLine, "pass")

        let readbackFail = ToneOutLiveVerdict.evaluate(
            allowMissing: false,
            deviceState: .running,
            boundUIDMatches: true,
            callbackCount: 150,
            renderErrorCount: 0,
            converterResult: .passed,
            readbackEnabled: true,
            readbackPassed: false
        )
        XCTAssertEqual(readbackFail.exitCode, 1)
        XCTAssertEqual(readbackFail.readbackStatusLine, "fail")

        // Actual output failure without read-back must still exit 1 (not 3).
        let outputFailNoReadback = ToneOutLiveVerdict.evaluate(
            allowMissing: false,
            deviceState: .running,
            boundUIDMatches: true,
            callbackCount: 150,
            renderErrorCount: 1,
            converterResult: .passed,
            readbackEnabled: false,
            readbackPassed: false
        )
        XCTAssertEqual(outputFailNoReadback.exitCode, 1)
        XCTAssertTrue(outputFailNoReadback.readbackStatusLine.contains("read-back not verified"))

        // device ran and disappeared before shutdown with --allow-missing:
        // attempted converter failure MUST exit 1, while skipped converter verification still exits 0.
        let disappearedConverterFailed = ToneOutLiveVerdict.evaluate(
            allowMissing: true,
            deviceState: .deviceMissing,
            boundUIDMatches: false,
            callbackCount: 120,
            renderErrorCount: 0,
            converterResult: .failed,
            readbackEnabled: false,
            readbackPassed: false
        )
        XCTAssertEqual(disappearedConverterFailed.exitCode, ToneOutExitCode.failed)
        XCTAssertEqual(disappearedConverterFailed.converterStatusLine, "fail")
        XCTAssertEqual(disappearedConverterFailed.readbackStatusLine, "read-back not verified")

        let disappearedConverterFailedWithPassingReadback = ToneOutLiveVerdict.evaluate(
            allowMissing: true,
            deviceState: .deviceMissing,
            boundUIDMatches: false,
            callbackCount: 120,
            renderErrorCount: 0,
            converterResult: .failed,
            readbackEnabled: true,
            readbackPassed: true
        )
        XCTAssertEqual(disappearedConverterFailedWithPassingReadback.exitCode, ToneOutExitCode.failed)
        XCTAssertEqual(disappearedConverterFailedWithPassingReadback.converterStatusLine, "fail")
        XCTAssertEqual(disappearedConverterFailedWithPassingReadback.readbackStatusLine, "pass")

        let trulyMissingConverterSkipped = ToneOutLiveVerdict.evaluate(
            allowMissing: true,
            deviceState: .deviceMissing,
            boundUIDMatches: false,
            callbackCount: 0,
            renderErrorCount: 0,
            converterResult: .skipped,
            readbackEnabled: false,
            readbackPassed: false
        )
        XCTAssertEqual(trulyMissingConverterSkipped.exitCode, ToneOutExitCode.verifiedPass)
        XCTAssertEqual(trulyMissingConverterSkipped.converterStatusLine, "skipped")
        XCTAssertEqual(trulyMissingConverterSkipped.readbackStatusLine, "read-back not verified")
    }

    func testLiveVerdictAllowMissingCoversOnlyMissingDeviceAndPreservesExitCodesForAllCombinations() {
        let states: [(label: String, state: OutputState)] = [
            ("running", .running),
            ("deviceMissing", .deviceMissing),
            ("failed", .failed("coreaudio error")),
            ("stopped", .stopped),
            ("starting", .starting),
        ]

        let outputProfiles: [(label: String, uidOK: Bool, callbacks: UInt64, renderErrors: UInt64)] = [
            ("all-ok", true, 150, 0),
            ("wrong-uid", false, 150, 0),
            ("zero-callbacks", true, 0, 0),
            ("render-error", true, 150, 1),
            ("missing-defaults", false, 0, 0),
        ]

        let converterResults: [(label: String, result: ConverterVerificationResult)] = [
            ("skipped", .skipped),
            ("passed", .passed),
            ("failed", .failed),
        ]

        let readbackModes: [(label: String, enabled: Bool, passed: Bool)] = [
            ("skipped", false, false),
            ("skipped-ignored-pass-flag", false, true),
            ("enabled-pass", true, true),
            ("enabled-fail", true, false),
        ]

        var evaluatedCases = 0
        for allowMissing in [false, true] {
            for st in states {
                for profile in outputProfiles {
                    for conv in converterResults {
                        for rb in readbackModes {
                            evaluatedCases += 1
                            let verdict = ToneOutLiveVerdict.evaluate(
                                allowMissing: allowMissing,
                                deviceState: st.state,
                                boundUIDMatches: profile.uidOK,
                                callbackCount: profile.callbacks,
                                renderErrorCount: profile.renderErrors,
                                converterResult: conv.result,
                                readbackEnabled: rb.enabled,
                                readbackPassed: rb.passed
                            )

                            let isRunning: Bool
                            let isMissing: Bool
                            switch st.state {
                            case .running:
                                isRunning = true
                                isMissing = false
                            case .deviceMissing:
                                isRunning = false
                                isMissing = true
                            case .failed, .stopped, .starting:
                                isRunning = false
                                isMissing = false
                            }
                            let outputChecksOK = isRunning
                                && profile.uidOK
                                && profile.callbacks > 0
                                && profile.renderErrors == 0
                                && conv.result == .passed

                            let expectedExit: Int32
                            if conv.result == .failed {
                                // Attempted converter verification failure ALWAYS exits 1, even with --allow-missing.
                                expectedExit = ToneOutExitCode.failed
                            } else if rb.enabled && !rb.passed {
                                // Failed read-back ALWAYS exits 1, even with --allow-missing.
                                expectedExit = ToneOutExitCode.failed
                            } else if allowMissing && isMissing {
                                // --allow-missing exempts missing-device operation (preserving skipped converter
                                // verification) unless render errors occurred.
                                expectedExit = profile.renderErrors == 0
                                    ? ToneOutExitCode.verifiedPass
                                    : ToneOutExitCode.failed
                            } else if !outputChecksOK {
                                expectedExit = ToneOutExitCode.failed
                            } else if rb.enabled {
                                expectedExit = ToneOutExitCode.verifiedPass
                            } else {
                                // Skipped read-back when device is present & healthy ALWAYS exits 3, even with --allow-missing.
                                expectedExit = ToneOutExitCode.readbackNotVerified
                            }

                            let ctx = "allowMissing=\(allowMissing) state=\(st.label) profile=\(profile.label) conv=\(conv.label) rb=\(rb.label)"
                            XCTAssertEqual(verdict.exitCode, expectedExit, "Wrong exit code for \(ctx)")
                            XCTAssertEqual(verdict.converterStatusLine, conv.result.statusLine, "Wrong converterStatusLine for \(ctx)")
                            if rb.enabled {
                                XCTAssertEqual(verdict.readbackStatusLine, rb.passed ? "pass" : "fail", "Wrong readbackStatusLine for \(ctx)")
                            } else {
                                XCTAssertEqual(verdict.readbackStatusLine, "read-back not verified", "Wrong readbackStatusLine for \(ctx)")
                            }
                        }
                    }
                }
            }
        }
        // 2 * 5 * 5 * 3 * 4 = 600 exhaustive combinations.
        XCTAssertEqual(evaluatedCases, 600)
    }

    // MARK: - Lock-free, allocation-free preallocated CToneOutRT input callback

    private static let testToneRenderState = OSAllocatedUnfairLock<(
        sampleRate: Double,
        frameOffset: Int,
        gateEnter: DispatchSemaphore?,
        gateRelease: DispatchSemaphore?
    )>(initialState: (48_000.0, 0, nil, nil))

    private static let fakeStereoInputRender: ToneOutInputRenderFn = { _, _, _, _, inNumberFrames, ioData in
        let (rate, startFrame, enterSem, releaseSem) = testToneRenderState.withLock { st -> (Double, Int, DispatchSemaphore?, DispatchSemaphore?) in
            let offset = st.frameOffset
            st.frameOffset += Int(inNumberFrames)
            return (st.sampleRate, offset, st.gateEnter, st.gateRelease)
        }
        if let enterSem, let releaseSem {
            enterSem.signal()
            releaseSem.wait()
        }

        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        guard buffers.count == 2,
              let lPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let rPtr = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
            return kAudioUnitErr_InvalidParameter
        }
        for i in 0..<Int(inNumberFrames) {
            let t = Double(startFrame + i) / rate
            lPtr[i] = Float(0.25 * sin(2.0 * Double.pi * 440.0 * t))
            rPtr[i] = Float(0.25 * sin(2.0 * Double.pi * 880.0 * t))
        }
        return noErr
    }

    func testLockFreePreallocatedInputCallbackPublishesSamplesEnforcesBoundsAndAssemblesAfterQuiescence() {
        let sampleRate = 48_000.0
        let capacityFrames: UInt32 = 12_000 // 0.25 s bounded storage
        let maxFramesPerCb: UInt32 = 512

        Self.testToneRenderState.withLock { st in
            st.sampleRate = sampleRate
            st.frameOffset = 0
            st.gateEnter = nil
            st.gateRelease = nil
        }

        guard let rtState = tone_out_input_rt_create(
            nil,
            sampleRate,
            maxFramesPerCb,
            capacityFrames,
            Self.fakeStereoInputRender
        ) else {
            return XCTFail("tone_out_input_rt_create failed")
        }
        defer { tone_out_input_rt_destroy(rtState) }

        var flags: AudioUnitRenderActionFlags = []
        var ts = AudioTimeStamp()

        // Inactive callback must not write frames.
        let inactiveStatus = tone_out_input_rt_callback(UnsafeMutableRawPointer(rtState), &flags, &ts, 1, 512, nil)
        XCTAssertEqual(inactiveStatus, noErr)
        XCTAssertEqual(tone_out_input_rt_written_frames(rtState), 0)

        tone_out_input_rt_set_active(rtState, true)

        // Feed 30 callbacks * 512 frames = 15,360 frames (> 12,000 bounded capacity!).
        for _ in 0..<30 {
            let status = tone_out_input_rt_callback(UnsafeMutableRawPointer(rtState), &flags, &ts, 1, 512, nil)
            XCTAssertEqual(status, noErr)
        }

        tone_out_input_rt_set_active(rtState, false)
        tone_out_input_rt_wait_quiescent(rtState)

        XCTAssertEqual(tone_out_input_rt_callback_count(rtState), 30)
        XCTAssertEqual(tone_out_input_rt_written_frames(rtState), UInt64(capacityFrames))
        XCTAssertEqual(tone_out_input_rt_dropped_frames(rtState), 15_360 - UInt64(capacityFrames))

        // Assemble segment strictly off the audio thread after quiescence and verify pitch & both channels!
        guard let segment = BlackHoleInputReader.assembleSegment(from: rtState, index: 0) else {
            return XCTFail("Expected non-nil assembled segment")
        }
        XCTAssertEqual(segment.left.count, Int(capacityFrames))
        XCTAssertEqual(segment.right.count, Int(capacityFrames))
        let report = StereoSignalVerifier.verify(
            label: "rt-preallocated-capture",
            left: segment.left,
            right: segment.right,
            sampleRate: segment.sampleRate,
            expectations: StereoSignalVerifier.Expectations(leftFreqHz: 440.0, rightFreqHz: 880.0)
        )
        XCTAssertTrue(report.passed, "Assembled lock-free segment failed verification: \(report.summaryLine)")
    }

    func testInputRTWaitQuiescentBlocksUntilInFlightCallbackExits() {
        let enterSem = DispatchSemaphore(value: 0)
        let releaseSem = DispatchSemaphore(value: 0)

        Self.testToneRenderState.withLock { st in
            st.sampleRate = 48_000.0
            st.frameOffset = 0
            st.gateEnter = enterSem
            st.gateRelease = releaseSem
        }
        defer {
            Self.testToneRenderState.withLock { st in
                st.gateEnter = nil
                st.gateRelease = nil
            }
        }

        guard let rtState = tone_out_input_rt_create(
            nil,
            48_000.0,
            512,
            4096,
            Self.fakeStereoInputRender
        ) else {
            return XCTFail("tone_out_input_rt_create failed")
        }
        defer { tone_out_input_rt_destroy(rtState) }

        tone_out_input_rt_set_active(rtState, true)

        let cbDone = DispatchSemaphore(value: 0)
        let rawPtr = UInt(bitPattern: UnsafeMutableRawPointer(rtState))
        DispatchQueue.global(qos: .userInteractive).async {
            var flags: AudioUnitRenderActionFlags = []
            var ts = AudioTimeStamp()
            let ptr = UnsafeMutableRawPointer(bitPattern: rawPtr)!
            _ = tone_out_input_rt_callback(ptr, &flags, &ts, 1, 512, nil)
            cbDone.signal()
        }

        XCTAssertEqual(enterSem.wait(timeout: .now() + 10), .success)

        // Deactivate and wait for quiescence on another thread: MUST NOT finish until callback exits!
        tone_out_input_rt_set_active(rtState, false)
        let quiescentDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let stateRef = ToneOutInputRTStateRef(bitPattern: rawPtr)!
            tone_out_input_rt_wait_quiescent(stateRef)
            quiescentDone.signal()
        }

        XCTAssertEqual(quiescentDone.wait(timeout: .now() + .milliseconds(40)), .timedOut)
        releaseSem.signal()
        XCTAssertEqual(cbDone.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(quiescentDone.wait(timeout: .now() + 10), .success)
        // Because active was flipped false before render returned, no frames were written after deactivation.
        XCTAssertEqual(tone_out_input_rt_written_frames(rtState), 0)
    }
}
