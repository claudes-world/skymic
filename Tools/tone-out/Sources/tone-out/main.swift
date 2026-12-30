// SPDX-License-Identifier: MIT

import CoreAudio
import Darwin
import Foundation
import MicLinkCore
import MicOutput
import os
import ToneOutCore

// Plays a generated stereo sine tone through BlackHoleOutput for N seconds and reports
// callback count, longest inter-callback gap, longest callback duration, channel RMS
// (measured strictly after pull quiescence), post-conversion AUConverter verification
// (no microphone permission required), and optional BlackHole input read-back behind
// `--verify-blackhole-input`.

enum ToneOutRunner {
    private static func timestampUTC() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    private static func formatState(_ state: OutputState) -> String {
        switch state {
        case .stopped:
            return "stopped"
        case .starting:
            return "starting"
        case .running:
            return "running"
        case .deviceMissing:
            return "deviceMissing"
        case .failed(let reason):
            return "failed(\(reason))"
        }
    }

    private static func enableCoreAudioInternalRunLoop() {
        var runLoop: UnsafeMutableRawPointer? = nil
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyRunLoop,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<UnsafeMutableRawPointer?>.size),
            &runLoop
        )
    }

    private static func queryThisProcessIO() -> String {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        func getU32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32 {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0
            var n = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioObjectGetPropertyData(obj, &a, 0, nil, &n, &v)
            return v
        }
        func getIDs(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var n: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
            var ids = [AudioObjectID](repeating: 0, count: Int(n) / MemoryLayout<AudioObjectID>.size)
            _ = AudioObjectGetPropertyData(obj, &a, 0, nil, &n, &ids)
            return ids
        }
        func getStr(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var v: Unmanaged<CFString>?
            var n = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(obj, &a, 0, nil, &n, &v) == noErr, let s = v else { return "?" }
            return s.takeRetainedValue() as String
        }

        let pid = getpid()
        for p in getIDs(sysObj, kAudioHardwarePropertyProcessObjectList)
        where Int32(bitPattern: getU32(p, kAudioProcessPropertyPID)) == pid {
            let inDevs = getIDs(p, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput)
                .map { getStr($0, kAudioDevicePropertyDeviceUID) }
            let outDevs = getIDs(p, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput)
                .map { getStr($0, kAudioDevicePropertyDeviceUID) }
            return "runningInput=\(getU32(p, kAudioProcessPropertyIsRunningInput)) runningOutput=\(getU32(p, kAudioProcessPropertyIsRunningOutput)) inputDevices=\(inDevs) outputDevices=\(outDevs)"
        }
        return "no Core Audio process object"
    }

    private static func printUsage() {
        let usage = """
        usage: tone-out [seconds] [--seconds N] [--freq Hz] [--right-freq Hz] [--amplitude 0..1] \
        [--start-timeout N] [--allow-missing] [--verify-converter-only] [--verify-blackhole-input] \
        [--expect-rates 48000,96000]
        """
        fputs("\(usage)\n", stderr)
    }

    private static func parseRateList(_ csv: String) -> [Double]? {
        let parts = csv.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { return nil }
        var rates: [Double] = []
        for p in parts {
            guard let v = Double(p), v > 0 else { return nil }
            rates.append(v)
        }
        return rates
    }

    private static func runConverterOnly(
        leftFreqHz: Double,
        rightFreqHz: Double,
        amplitude: Double,
        rates: [Double]
    ) -> Never {
        print("[\(timestampUTC())] tone-out --verify-converter-only leftHz=\(leftFreqHz) rightHz=\(rightFreqHz) amp=\(amplitude)")
        do {
            let reports = try ConverterVerifier.verifyRatesAndLiveSwitch(
                rates: rates,
                liveSwitch: (48_000, 96_000),
                leftFreqHz: leftFreqHz,
                rightFreqHz: rightFreqHz,
                amplitude: amplitude,
                durationPerSegmentSeconds: 0.4
            )
            var allPassed = !reports.isEmpty
            for report in reports {
                print("converter_segment: \(report.summaryLine)")
                if !report.passed {
                    allPassed = false
                }
            }
            print("converter_verified: \(allPassed ? "pass" : "fail")")
            fflush(stdout)
            exit(allPassed ? 0 : 1)
        } catch {
            fputs("ERROR: converter verification failed: \(error)\n", stderr)
            print("converter_verified: fail")
            fflush(stdout)
            exit(1)
        }
    }

    static func run(args: [String] = Array(CommandLine.arguments.dropFirst())) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        setvbuf(stderr, nil, _IOLBF, 0)

        var durationSeconds = 3.0
        var leftFreqHz = 440.0
        var rightFreqHz = 880.0
        var amplitude = 0.25
        var startTimeoutSeconds = 5.0
        var allowMissing = false
        var verifyConverterOnly = false
        var verifyBlackHoleInput = false
        var expectedRates: [Double] = []

        var idx = 0
        while idx < args.count {
            switch args[idx] {
            case "--seconds":
                guard idx + 1 < args.count, let v = Double(args[idx + 1]), v > 0 else {
                    printUsage()
                    exit(2)
                }
                durationSeconds = v
                idx += 2
            case "--freq":
                guard idx + 1 < args.count, let v = Double(args[idx + 1]), v > 0 else { exit(2) }
                leftFreqHz = v
                idx += 2
            case "--right-freq":
                guard idx + 1 < args.count, let v = Double(args[idx + 1]), v > 0 else { exit(2) }
                rightFreqHz = v
                idx += 2
            case "--amplitude":
                guard idx + 1 < args.count, let v = Double(args[idx + 1]), v >= 0, v <= 1 else { exit(2) }
                amplitude = v
                idx += 2
            case "--start-timeout":
                guard idx + 1 < args.count, let v = Double(args[idx + 1]), v > 0 else { exit(2) }
                startTimeoutSeconds = v
                idx += 2
            case "--allow-missing":
                allowMissing = true
                idx += 1
            case "--verify-converter-only":
                verifyConverterOnly = true
                idx += 1
            case "--verify-blackhole-input":
                verifyBlackHoleInput = true
                idx += 1
            case "--expect-rates":
                guard idx + 1 < args.count, let list = parseRateList(args[idx + 1]) else {
                    printUsage()
                    exit(2)
                }
                expectedRates = list
                idx += 2
            case "-h", "--help":
                printUsage()
                exit(0)
            default:
                if let positional = Double(args[idx]), positional > 0 {
                    durationSeconds = positional
                    idx += 1
                } else {
                    fputs("unknown argument: \(args[idx])\n", stderr)
                    exit(2)
                }
            }
        }

        if verifyConverterOnly {
            let rates = expectedRates.isEmpty ? [44_100, 48_000, 96_000] : expectedRates
            runConverterOnly(
                leftFreqHz: leftFreqHz,
                rightFreqHz: rightFreqHz,
                amplitude: amplitude,
                rates: rates
            )
        }

        enableCoreAudioInternalRunLoop()

        let output = BlackHoleOutput()
        let generator = StereoToneGenerator(
            leftFreqHz: leftFreqHz,
            rightFreqHz: rightFreqHz,
            amplitude: amplitude
        )

        let observedRatesLock = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let stateHistoryLock = OSAllocatedUnfairLock<[String]>(initialState: [])
        let stopRequestedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        let tokenLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

        let allocateToken: @Sendable () -> UInt64 = {
            tokenLock.withLock { current in
                current &+= 1
                return current
            }
        }

        output.onState = { token, state in
            let label = formatState(state)
            stateHistoryLock.withLock { $0.append(label) }
            print("[\(timestampUTC())] token=\(token) state=\(label)")
        }

        output.onStreamEvent = { event in
            switch event {
            case .willStop:
                print("[\(timestampUTC())] stream=willStop")
            case .willStart(let timing, let onDevice):
                let rate = output.metricsSnapshot().deviceSampleRate
                if onDevice && rate > 0 {
                    observedRatesLock.withLock { rates in
                        if rates.last != rate {
                            rates.append(rate)
                        }
                    }
                }
                print(
                    String(
                        format: "[%@] stream=willStart(onDevice=%@ client=%.0fHz/%dch ioBuf=%.2fms lat=%.2fms deviceRate=%.0fHz)",
                        timestampUTC(),
                        onDevice ? "true" : "false",
                        timing.format.sampleRate,
                        timing.format.channels,
                        timing.ioBufferSeconds * 1000.0,
                        timing.latencySeconds * 1000.0,
                        rate
                    )
                )
            }
        }

        let allowMissingFlag = allowMissing
        output.onDeviceReturned = {
            guard !stopRequestedLock.withLock({ $0 }) else { return }
            print("[\(timestampUTC())] event=deviceReturned")
            if allowMissingFlag {
                let next = allocateToken()
                output.setRunning(true, token: next)
            }
        }

        output.replacePull { samples, frames, format in
            generator.fill(samples, frames: frames, format: format)
        }

        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let sigQueue = DispatchQueue(label: "do.claude.skymic.tone-out.signals")
        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
        sigInt.setEventHandler { stopRequestedLock.withLock { $0 = true } }
        sigInt.resume()
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
        sigTerm.setEventHandler { stopRequestedLock.withLock { $0 = true } }
        sigTerm.resume()

        // Optional BlackHole input read-back is ONLY started when `--verify-blackhole-input` is explicitly set.
        var inputReader: BlackHoleInputReader? = nil
        if verifyBlackHoleInput {
            let reader = BlackHoleInputReader()
            do {
                try reader.start()
                inputReader = reader
                print("[\(timestampUTC())] blackhole_input_readback=started")
            } catch {
                fputs("[\(timestampUTC())] ERROR: failed to start BlackHole input read-back: \(error)\n", stderr)
                output.replacePull(nil)
                sigInt.cancel()
                sigTerm.cancel()
                exit(2)
            }
        }

        print("[\(timestampUTC())] tone-out starting seconds=\(durationSeconds) leftHz=\(leftFreqHz) rightHz=\(rightFreqHz) amp=\(amplitude) readback=\(verifyBlackHoleInput)")
        output.setRunning(true, token: allocateToken())

        let startDeadline = Date().addingTimeInterval(startTimeoutSeconds)
        var startedOnDeviceAt: Date?
        while Date() < startDeadline && !stopRequestedLock.withLock({ $0 }) {
            let currentState = output.state
            switch currentState {
            case .running:
                startedOnDeviceAt = Date()
            case .deviceMissing, .failed:
                break
            case .starting, .stopped:
                break
            }
            if startedOnDeviceAt != nil {
                break
            }
            if !allowMissing {
                if case .deviceMissing = currentState {
                    break
                }
                if case .failed = currentState {
                    break
                }
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }

        let stateAfterStart = output.state
        if case .starting = stateAfterStart {
            print("[\(timestampUTC())] ERROR: timed out after \(startTimeoutSeconds)s while opening BlackHole2ch_UID (a system permission prompt may be blocking Core Audio)")
            print("device_state: \(formatState(stateAfterStart))")
            _ = inputReader?.stop()
            output.setRunning(false, token: allocateToken())
            output.replacePull(nil)
            fflush(stdout)
            sigInt.cancel()
            sigTerm.cancel()
            exit(2)
        }

        let playStart = Date()
        let playDeadline = playStart.addingTimeInterval(durationSeconds)
        var lastRetryAt = playStart
        var midRunProcessIO = "not sampled"
        var sampledMidRun = false

        while Date() < playDeadline && !stopRequestedLock.withLock({ $0 }) {
            let now = Date()
            if !sampledMidRun && now.timeIntervalSince(playStart) >= min(0.5, durationSeconds * 0.5) {
                midRunProcessIO = queryThisProcessIO()
                sampledMidRun = true
            }
            if allowMissing,
               now.timeIntervalSince(lastRetryAt) >= Double(Timing.receiverOutputRetryDelayMs) / 1000.0 {
                switch output.state {
                case .deviceMissing, .failed:
                    lastRetryAt = now
                    output.setRunning(true, token: allocateToken())
                case .stopped, .starting, .running:
                    break
                }
            }
            let snap = output.metricsSnapshot()
            if snap.deviceSampleRate > 0 {
                observedRatesLock.withLock { rates in
                    if rates.last != snap.deviceSampleRate {
                        rates.append(snap.deviceSampleRate)
                    }
                }
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        let playElapsed = Date().timeIntervalSince(playStart)
        if !sampledMidRun {
            midRunProcessIO = queryThisProcessIO()
        }

        let finalStateBeforeStop = output.state
        let snap = output.metricsSnapshot()
        let observedRates = observedRatesLock.withLock { $0 }

        // Quiesce pull via replacePull(nil) BEFORE reading generator.channelRMSdBFS().
        let channelStats = ToneQuiescenceCollector.detachAndMeasure(
            output: output,
            generator: generator
        )
        output.stopAndWait(token: allocateToken())
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))

        sigInt.cancel()
        sigTerm.cancel()

        // Verify post-conversion pitch & channels via AUConverter (no mic permission required).
        // across the observed device rate(s) using the exact tone parameters.
        let expectations = StereoSignalVerifier.Expectations(
            leftFreqHz: leftFreqHz,
            rightFreqHz: rightFreqHz,
            minRMSdBFS: -30.0
        )
        let ratesForConverter: [Double]
        if !observedRates.isEmpty {
            ratesForConverter = observedRates
        } else if snap.deviceSampleRate > 0 {
            ratesForConverter = [snap.deviceSampleRate]
        } else {
            ratesForConverter = []
        }

        var converterReports: [StereoVerificationReport] = []
        let converterResult: ConverterVerificationResult
        if ratesForConverter.isEmpty {
            converterResult = .skipped
        } else {
            do {
                let livePair: (Double, Double)? = ratesForConverter.count >= 2
                    ? (ratesForConverter[0], ratesForConverter[ratesForConverter.count - 1])
                    : nil
                let uniqueRates = Array(Set(ratesForConverter)).sorted()
                converterReports = try ConverterVerifier.verifyRatesAndLiveSwitch(
                    rates: uniqueRates,
                    liveSwitch: livePair,
                    leftFreqHz: leftFreqHz,
                    rightFreqHz: rightFreqHz,
                    amplitude: amplitude,
                    durationPerSegmentSeconds: 0.35
                )
                let allPassed = !converterReports.isEmpty && converterReports.allSatisfy(\.passed)
                converterResult = allPassed ? .passed : .failed
            } catch {
                fputs("[\(timestampUTC())] ERROR: post-conversion verification threw: \(error)\n", stderr)
                converterResult = .failed
            }
        }

        // Evaluate in-memory BlackHole read-back when `--verify-blackhole-input` is enabled.
        var readbackReports: [StereoVerificationReport] = []
        var readbackPassed = false
        if let inputReader {
            readbackReports = inputReader.stopAndVerify(expectations: expectations)
            if readbackReports.isEmpty {
                readbackPassed = false
            } else {
                readbackPassed = readbackReports.allSatisfy(\.passed)
            }
            if !expectedRates.isEmpty {
                var matchedIdx = 0
                for rep in readbackReports where rep.passed {
                    if matchedIdx < expectedRates.count && abs(rep.sampleRate - expectedRates[matchedIdx]) < 1.0 {
                        matchedIdx += 1
                    }
                }
                if matchedIdx < expectedRates.count {
                    readbackPassed = false
                }
            }
        }

        let verdict = ToneOutLiveVerdict.evaluate(
            allowMissing: allowMissing,
            deviceState: finalStateBeforeStop,
            boundUIDMatches: snap.boundDeviceUID == BlackHoleOutput.requiredDeviceUID,
            callbackCount: snap.callbackCount,
            renderErrorCount: snap.renderErrorCount,
            converterResult: converterResult,
            readbackEnabled: verifyBlackHoleInput,
            readbackPassed: readbackPassed
        )

        let effectiveClientRate = playElapsed > 0 ? Double(snap.totalFramesRendered) / playElapsed : 0.0
        let longestGapMs = snap.longestGapSeconds * 1000.0
        let longestDurationMs = snap.longestCallbackDurationSeconds * 1000.0
        let longestDurationUs = snap.longestCallbackDurationSeconds * 1_000_000.0

        print("--- tone-out summary ---")
        print("device_state: \(formatState(finalStateBeforeStop))")
        print("state_after_stop: \(formatState(output.state))")
        print("bound_device_uid: \(snap.boundDeviceUID ?? "none")")
        print("bound_device_id: \(snap.boundDeviceID)")
        print(String(format: "device_sample_rate_hz: %.0f", snap.deviceSampleRate))
        print("observed_device_rates_hz: \(observedRates.map { String(format: "%.0f", $0) }.joined(separator: ","))")
        print("device_buffer_frames: \(snap.deviceBufferFrames)")
        print("client_format: 48000 Hz, 2 ch, Int16")
        print(String(format: "elapsed_seconds: %.3f", playElapsed))
        print("callback_count: \(snap.callbackCount)")
        print("drain_callback_count: \(snap.drainCallbackCount)")
        print("total_frames_rendered: \(snap.totalFramesRendered)")
        print(String(format: "effective_client_rate_hz: %.1f", effectiveClientRate))
        print(String(format: "longest_gap_ms: %.3f", longestGapMs))
        print(String(format: "longest_callback_duration_ms: %.3f (%.1f us)", longestDurationMs, longestDurationUs))
        print("render_errors: \(snap.renderErrorCount) (last=\(snap.lastRenderError))")
        print("rebuilds: \(snap.rebuildCount)")
        print(String(format: "left_rms_dbfs: %.2f", channelStats.leftDBFS))
        print(String(format: "right_rms_dbfs: %.2f", channelStats.rightDBFS))
        print(String(format: "level_dbfs: %.2f (left_rms=%.2f dBFS, right_rms=%.2f dBFS)", snap.levelDBFS, channelStats.leftDBFS, channelStats.rightDBFS))
        for rep in converterReports {
            print("converter_segment: \(rep.summaryLine)")
        }
        print("converter_verified: \(verdict.converterStatusLine)")
        for rep in readbackReports {
            print("readback_segment: \(rep.summaryLine)")
        }
        print("readback_verified: \(verdict.readbackStatusLine)")
        print("verification_status: \(verdict.verificationStatusLine)")
        print("process_io: \(midRunProcessIO)")
        fflush(stdout)

        exit(verdict.exitCode)
    }
}

ToneOutRunner.run()
