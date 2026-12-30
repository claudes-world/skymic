// SPDX-License-Identifier: MIT

import XCTest
@testable import MicLinkCore

final class GapStatisticsTests: XCTestCase {
    func testEmptyAndSingleCallbackHaveNoGap() {
        var stats = GapStatistics()
        XCTAssertEqual(stats.callbackCount, 0)
        XCTAssertEqual(stats.longestGapSeconds, 0)
        XCTAssertEqual(stats.gapsOverThreshold, 0)
        XCTAssertNil(stats.lastGapSeconds)
        XCTAssertNil(stats.firstCallbackTime)
        XCTAssertNil(stats.lastCallbackTime)

        stats.recordCallback(at: 100.0)
        XCTAssertEqual(stats.callbackCount, 1)
        XCTAssertEqual(stats.longestGapSeconds, 0)
        XCTAssertEqual(stats.gapsOverThreshold, 0)
        XCTAssertNil(stats.lastGapSeconds)
        XCTAssertEqual(stats.firstCallbackTime, 100.0)
        XCTAssertEqual(stats.lastCallbackTime, 100.0)
        XCTAssertEqual(stats.ongoingGap(at: 100.25) ?? -1, 0.25, accuracy: 1e-9)
        XCTAssertEqual(stats.startupLatency(sessionStart: 99.8) ?? -1, 0.2, accuracy: 1e-9)
    }

    func testOutstandingGapIncludedWithoutDoubleCountingOnRecoveryAndFinalization() {
        var stats = GapStatistics()
        let step = 512.0 / 48_000.0

        // 20 minutes of good callbacks.
        var t = 0.0
        let twentyMinutes = 20.0 * 60.0
        while t < twentyMinutes {
            stats.recordCallback(at: t, frames: 512, sampleRate: 48_000, allZero: false, muted: false)
            t += step
        }
        let lastGoodTime = stats.lastCallbackTime!
        XCTAssertEqual(stats.gapsOverThreshold, 0)
        XCTAssertLessThan(stats.longestGapSeconds, 0.02)

        // 10 minutes pass with NO callbacks arriving -> outstanding gap MUST appear immediately.
        let thirtyMinutes = lastGoodTime + 10.0 * 60.0
        XCTAssertEqual(stats.effectiveLongestGap(at: thirtyMinutes), 600.0, accuracy: 1e-6)
        XCTAssertEqual(stats.effectiveGapsOverThreshold(at: thirtyMinutes), 1)

        // If a callback finally arrives after 605s, it must count as ONE gap (not double-counted!).
        var recoveringStats = stats
        recoveringStats.recordCallback(at: lastGoodTime + 605.0, frames: 512, sampleRate: 48_000, allZero: false, muted: false)
        XCTAssertEqual(recoveringStats.gapsOverThreshold, 1)
        XCTAssertEqual(recoveringStats.longestGapSeconds, 605.0, accuracy: 1e-6)
        XCTAssertEqual(recoveringStats.effectiveGapsOverThreshold(at: lastGoodTime + 605.01), 1)

        // If instead Stop is called at 30 minutes, finalize folds the 600s outage once without double-counting.
        stats.finalize(at: thirtyMinutes)
        XCTAssertEqual(stats.gapsOverThreshold, 1)
        XCTAssertEqual(stats.longestGapSeconds, 600.0, accuracy: 1e-6)
        XCTAssertEqual(stats.effectiveGapsOverThreshold(at: thirtyMinutes + 50.0), 1)
        // Re-finalizing is idempotent.
        stats.finalize(at: thirtyMinutes + 100.0)
        XCTAssertEqual(stats.gapsOverThreshold, 1)
        XCTAssertEqual(stats.longestGapSeconds, 600.0, accuracy: 1e-6)
    }

    func testSteadyCallbacksAt512Frames10Point67Milliseconds() {
        var stats = GapStatistics()
        let step = 512.0 / 48_000.0 // 10.6667 ms
        for i in 0..<1000 {
            stats.recordCallback(
                at: Double(i) * step,
                frames: 512,
                sampleRate: 48_000,
                allZero: false,
                muted: false
            )
        }

        XCTAssertEqual(stats.callbackCount, 1000)
        XCTAssertEqual(stats.longestGapSeconds, step, accuracy: 1e-6)
        XCTAssertEqual(stats.gapsOverThreshold, 0)
        XCTAssertEqual(stats.renderedAudioSeconds, 1000.0 * step, accuracy: 1e-9)
        XCTAssertEqual(stats.callbackSizeSpread.minFrames, 512)
        XCTAssertEqual(stats.callbackSizeSpread.maxFrames, 512)
        XCTAssertEqual(stats.callbackSizeSpread.averageFrames, 512.0, accuracy: 1e-9)
        XCTAssertEqual(stats.callbackSizeSpread.buckets, [CallbackSizeBucket(frames: 512, sampleRateHz: 48_000, count: 1000)])
        XCTAssertEqual(stats.callbackSizeSpread.formattedSummary(sampleRate: 48_000), "512 fr (10.67 ms)")
        XCTAssertFalse(stats.silentInput.hasFault)
        XCTAssertEqual(stats.silentInput.totalExactZeroSeconds, 0, accuracy: 1e-9)
    }

    func testCallbackSizeSpreadTracksVariableSizesAndPerSampleRateBuckets() {
        var stats = GapStatistics()
        let sizes: [UInt32] = [256, 480, 512, 512, 512, 1024]
        var t = 0.0
        for frames in sizes {
            stats.recordCallback(at: t, frames: frames, sampleRate: 48_000, allZero: false, muted: false)
            t += Double(frames) / 48_000.0
        }

        let spread = stats.callbackSizeSpread
        XCTAssertEqual(spread.minFrames, 256)
        XCTAssertEqual(spread.maxFrames, 1024)
        XCTAssertEqual(spread.lastFrames, 1024)
        XCTAssertEqual(spread.callbackCount, 6)
        XCTAssertEqual(spread.averageFrames, Double(256 + 480 + 512 * 3 + 1024) / 6.0, accuracy: 1e-9)
        XCTAssertTrue(spread.formattedSummary(sampleRate: 48_000).contains("256–1024 fr"))
        XCTAssertTrue(spread.formattedDistribution(sampleRate: 48_000).contains("512 fr (10.67 ms): 3"))

        // Now switch sample rate to 44,100 Hz and record 512-frame callbacks.
        // Historical 48 kHz buckets must NOT be converted at 44.1 kHz.
        for _ in 0..<4 {
            stats.recordCallback(at: t, frames: 512, sampleRate: 44_100, allZero: false, muted: false)
            t += 512.0 / 44_100.0
        }
        let multiSpread = stats.callbackSizeSpread
        XCTAssertEqual(multiSpread.distinctSampleRatesHz, [44_100, 48_000])
        let dist = multiSpread.formattedDistribution(sampleRate: 44_100)
        XCTAssertTrue(dist.contains("512 fr @ 48000 Hz (10.67 ms): 3"), "Got: \(dist)")
        XCTAssertTrue(dist.contains("512 fr @ 44100 Hz (11.61 ms): 4"), "Got: \(dist)")
        let summary = multiSpread.formattedSummary(sampleRate: 44_100)
        XCTAssertTrue(summary.contains("across 2 rates"), "Got: \(summary)")
    }

    func testExactZeroUnmutedTrackingAndFaultDetectionAndDiscontinuityBreak() {
        var stats = GapStatistics()
        let step = 480.0 / 48_000.0 // 10 ms per callback
        var t = 0.0

        // 0.5 s of non-zero audio -> no zero time.
        for _ in 0..<50 {
            stats.recordCallback(at: t, frames: 480, sampleRate: 48_000, allZero: false, muted: false)
            t += step
        }
        XCTAssertEqual(stats.silentInput.totalExactZeroSeconds, 0, accuracy: 1e-9)
        XCTAssertFalse(stats.silentInput.hasFault)

        // 2.0 s of exact zero while MUTED -> must NOT count toward unmuted exact-zero fault.
        for _ in 0..<200 {
            stats.recordCallback(at: t, frames: 480, sampleRate: 48_000, allZero: true, muted: true)
            t += step
        }
        XCTAssertEqual(stats.silentInput.totalExactZeroSeconds, 0, accuracy: 1e-9)
        XCTAssertFalse(stats.silentInput.hasFault)

        // Exactly 1.000 s (48,000 frames @ 48 kHz) of exact zero -> NOT strictly over 1 s!
        for _ in 0..<100 {
            stats.recordCallback(at: t, frames: 480, sampleRate: 48_000, allZero: true, muted: false)
            t += step
        }
        XCTAssertEqual(stats.silentInput.totalExactZeroSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(stats.silentInput.longestExactZeroRunSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(stats.silentInput.runsOverOneSecond, 0)
        XCTAssertFalse(stats.silentInput.hasFault)

        // Non-zero callback breaks the run.
        stats.recordCallback(at: t, frames: 480, sampleRate: 48_000, allZero: false, muted: false)
        t += step
        XCTAssertEqual(stats.silentInput.currentExactZeroRunSeconds, 0, accuracy: 1e-9)

        // Two 0.6s zero runs separated by an interruption/discontinuity must NOT merge into a 1.2s fault!
        for _ in 0..<60 {
            stats.recordCallback(at: t, frames: 480, sampleRate: 48_000, allZero: true, muted: false)
            t += step
        }
        // Outage gap of 2.0s (discontinuity)
        t += 2.0
        for _ in 0..<60 {
            stats.recordCallback(at: t, frames: 480, sampleRate: 48_000, allZero: true, muted: false)
            t += step
        }
        XCTAssertEqual(stats.silentInput.longestExactZeroRunSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(stats.silentInput.runsOverOneSecond, 0)
        XCTAssertFalse(stats.silentInput.hasFault)

        // Non-zero callback then 1.5 s continuous exact zero while UNMUTED -> triggers fault (> 1.0 s).
        stats.recordCallback(at: t, frames: 480, sampleRate: 48_000, allZero: false, muted: false)
        t += step
        for _ in 0..<150 {
            stats.recordCallback(at: t, frames: 480, sampleRate: 48_000, allZero: true, muted: false)
            t += step
        }
        XCTAssertEqual(stats.silentInput.longestExactZeroRunSeconds, 1.5, accuracy: 1e-6)
        XCTAssertEqual(stats.silentInput.currentExactZeroRunSeconds, 1.5, accuracy: 1e-6)
        XCTAssertEqual(stats.silentInput.runsOverOneSecond, 1)
        XCTAssertTrue(stats.silentInput.hasFault)
        XCTAssertTrue(stats.silentInput.isFaultActive)
    }

    func testGapOverOneSecondThresholdBoundary() {
        var stats = GapStatistics()
        stats.recordCallback(at: 1.0)
        // Exactly 1.0s is NOT strictly over 1 second.
        stats.recordCallback(at: 2.0)
        XCTAssertEqual(stats.longestGapSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(stats.gapsOverThreshold, 0)

        // Strictly over 1.0s counts.
        stats.recordCallback(at: 3.001)
        XCTAssertEqual(stats.longestGapSeconds, 1.001, accuracy: 1e-9)
        XCTAssertEqual(stats.gapsOverThreshold, 1)

        // Larger gap updates longest and increments count.
        stats.recordCallback(at: 7.501)
        XCTAssertEqual(stats.longestGapSeconds, 4.5, accuracy: 1e-9)
        XCTAssertEqual(stats.gapsOverThreshold, 2)

        // Shorter gap afterward preserves longestGapSeconds.
        stats.recordCallback(at: 7.511)
        XCTAssertEqual(stats.longestGapSeconds, 4.5, accuracy: 1e-9)
        XCTAssertEqual(stats.gapsOverThreshold, 2)
        XCTAssertEqual(stats.lastGapSeconds ?? -1, 0.010, accuracy: 1e-9)
    }

    func testIgnoresBackwardsAndInvalidTimestamps() {
        var stats = GapStatistics()
        stats.recordCallback(at: 10.0)
        stats.recordCallback(at: 10.02)
        stats.recordCallback(at: 9.5) // backwards timestamp
        stats.recordCallback(at: .nan)
        stats.recordCallback(at: .infinity)
        stats.recordCallback(at: -1.0)
        stats.recordCallback(at: 10.05)

        XCTAssertEqual(stats.longestGapSeconds, 0.03, accuracy: 1e-9)
        XCTAssertEqual(stats.gapsOverThreshold, 0)
        XCTAssertEqual(stats.callbackCount, 4)
    }

    func testResetClearsAllFields() {
        var stats = GapStatistics()
        stats.recordCallback(at: 0.0, frames: 512, sampleRate: 48_000, allZero: true, muted: false)
        stats.recordCallback(at: 2.5, frames: 1024, sampleRate: 48_000, allZero: true, muted: false)
        XCTAssertEqual(stats.gapsOverThreshold, 1)
        XCTAssertGreaterThan(stats.callbackSizeSpread.callbackCount, 0)
        XCTAssertGreaterThan(stats.silentInput.totalExactZeroSeconds, 0)

        stats.reset()
        XCTAssertEqual(stats.callbackCount, 0)
        XCTAssertEqual(stats.longestGapSeconds, 0)
        XCTAssertEqual(stats.gapsOverThreshold, 0)
        XCTAssertNil(stats.lastGapSeconds)
        XCTAssertNil(stats.firstCallbackTime)
        XCTAssertNil(stats.lastCallbackTime)
        XCTAssertEqual(stats.renderedAudioSeconds, 0)
        XCTAssertEqual(stats.callbackSizeSpread, CallbackSizeSpread())
        XCTAssertEqual(stats.silentInput, SilentInputStatistics())
    }

    func testAllCaptureStatesHaveDistinctWording() {
        let states: [(CaptureState, Bool)] = [
            (.off, false),
            (.starting, false),
            (.recovering, false),
            (.running, false),
            (.running, true),
            (.permissionDenied, false),
            (.noInputAvailable, false),
            (.microphoneCoveredOrMuted("Smart Folio closed"), false),
            (.interrupted("Another app or call"), false),
            (.needsForeground, false),
            (.needsUserStart, false),
            (.hardwareFailure("Audio unit start failed"), false),
        ]
        let descriptions = states.map { CaptureDiagnosticsSnapshot.stateDescription($0.0, muted: $0.1) }
        XCTAssertEqual(Set(descriptions).count, descriptions.count)
        XCTAssertTrue(CaptureDiagnosticsSnapshot.stateDescription(.recovering, muted: false).localizedCaseInsensitiveContains("recovering"))
        XCTAssertTrue(CaptureDiagnosticsSnapshot.stateDescription(.permissionDenied, muted: false).localizedCaseInsensitiveContains("permission"))
        XCTAssertTrue(CaptureDiagnosticsSnapshot.stateDescription(.noInputAvailable, muted: false).localizedCaseInsensitiveContains("no input"))
        XCTAssertTrue(CaptureDiagnosticsSnapshot.stateDescription(.microphoneCoveredOrMuted("Cover"), muted: false).localizedCaseInsensitiveContains("covered or muted"))
        XCTAssertTrue(CaptureDiagnosticsSnapshot.stateDescription(.interrupted("Call"), muted: false).localizedCaseInsensitiveContains("interrupted"))
        XCTAssertTrue(CaptureDiagnosticsSnapshot.stateDescription(.hardwareFailure("Err"), muted: false).localizedCaseInsensitiveContains("hardware failure"))
        XCTAssertTrue(CaptureDiagnosticsSnapshot.stateDescription(.needsForeground, muted: false).localizedCaseInsensitiveContains("foreground"))
        XCTAssertTrue(CaptureDiagnosticsSnapshot.stateDescription(.needsUserStart, muted: false).localizedCaseInsensitiveContains("needs start"))
    }

    func testVerdictCoversPassTooShortAndFailureCases() {
        let now = Date(timeIntervalSince1970: 1_767_000_000)

        // No run yet
        let empty = CaptureDiagnosticsSnapshot()
        XCTAssertEqual(empty.verdict().kind, .noRun)

        // 30+ min in background, no gaps > 1s, no silent fault -> Passed
        let passSnap = CaptureDiagnosticsSnapshot(
            startedAt: now,
            elapsedSeconds: 1860,
            renderedAudioSeconds: 1859,
            callbackCount: 174_375,
            longestGapSeconds: 0.015,
            gapsOverOneSecond: 0,
            backgroundIntervals: [
                BackgroundIntervalRecord(
                    startedAt: now.addingTimeInterval(30),
                    endedAt: now.addingTimeInterval(1840),
                    startMonotonicOffsetSeconds: 30,
                    endMonotonicOffsetSeconds: 1840,
                    durationSeconds: 1810,
                    callbackCount: 169_687,
                    renderedAudioSeconds: 1810,
                    longestGapSeconds: 0.015,
                    gapsOverOneSecond: 0
                ),
            ]
        )
        XCTAssertEqual(passSnap.verdict().kind, .passed)

        // 35 min total elapsed in foreground, only 5 min in background, no faults -> Too short (NOT failure!)
        let shortSnap = CaptureDiagnosticsSnapshot(
            startedAt: now,
            elapsedSeconds: 2100,
            renderedAudioSeconds: 2100,
            callbackCount: 196_875,
            longestGapSeconds: 0.012,
            gapsOverOneSecond: 0,
            backgroundIntervals: [
                BackgroundIntervalRecord(
                    startedAt: now.addingTimeInterval(1800),
                    endedAt: now.addingTimeInterval(2100),
                    startMonotonicOffsetSeconds: 1800,
                    endMonotonicOffsetSeconds: 2100,
                    durationSeconds: 300,
                    callbackCount: 28_125,
                    renderedAudioSeconds: 300,
                    longestGapSeconds: 0.012,
                    gapsOverOneSecond: 0
                ),
            ]
        )
        let shortVerdict = shortSnap.verdict()
        XCTAssertEqual(shortVerdict.kind, .tooShort)
        XCTAssertTrue(shortVerdict.summary.localizedCaseInsensitiveContains("too short"))
        XCTAssertTrue(shortVerdict.summary.localizedCaseInsensitiveContains("not a failure"))

        // Gap > 1s inside the background interval -> Failed
        var gapFail = passSnap
        gapFail.longestGapSeconds = 1.5
        gapFail.gapsOverOneSecond = 1
        gapFail.backgroundIntervals[0].longestGapSeconds = 1.5
        gapFail.backgroundIntervals[0].gapsOverOneSecond = 1
        XCTAssertEqual(gapFail.verdict().kind, .failed)

        // Silent mic fault inside the background interval -> Failed
        var silentFail = passSnap
        silentFail.silentInput = SilentInputStatistics(
            exactZeroCallbacks: 120,
            totalExactZeroSeconds: 1.28,
            currentExactZeroRunSeconds: 0,
            longestExactZeroRunSeconds: 1.28,
            runsOverOneSecond: 1
        )
        silentFail.backgroundIntervals[0].exactZeroUnmutedSeconds = 1.28
        silentFail.backgroundIntervals[0].longestExactZeroRunSeconds = 1.28
        silentFail.backgroundIntervals[0].exactZeroRunsOverOneSecond = 1
        XCTAssertEqual(silentFail.verdict().kind, .failed)

        // Zero callbacks -> Failed
        let zeroCallbacks = CaptureDiagnosticsSnapshot(
            startedAt: now,
            elapsedSeconds: 10,
            callbackCount: 0
        )
        XCTAssertEqual(zeroCallbacks.verdict().kind, .failed)
    }

    func testOtherAudioSummaryDoesNotSayYesAfterSingleSample() {
        var snap = CaptureDiagnosticsSnapshot()
        XCTAssertTrue(snap.formattedOtherAudioSummary(isRunning: false).contains("Not sampled"))

        snap.recordOtherAudioSample(isPlaying: true, expectedSamples: 1, samplingGapSeconds: 1.0, currentAbsenceSeconds: 0)
        for i in 2...100 {
            snap.recordOtherAudioSample(isPlaying: false, expectedSamples: i, samplingGapSeconds: 1.0, currentAbsenceSeconds: Double(i - 1))
        }
        let summary = snap.formattedOtherAudioSummary(isRunning: false)
        XCTAssertFalse(summary.hasPrefix("Yes"), "1/100 samples must not read plain Yes: \(summary)")
        XCTAssertTrue(summary.contains("1/100"), "Got: \(summary)")
        XCTAssertTrue(summary.contains("expected 100"), "Got: \(summary)")
    }

    func testDiagnosticsSnapshotCodableAndFormattedReport() throws {
        let start = Date(timeIntervalSince1970: 1_767_000_000)
        let interruptionTime = start.addingTimeInterval(120)
        let sessionEntry1 = AudioSessionSnapshot(
            timestamp: start,
            trigger: "Activation",
            category: "playAndRecord",
            mode: "default",
            options: ["mixWithOthers", "defaultToSpeaker", "allowBluetoothA2DP"],
            inputPort: "iPad Microphone (builtInMic)",
            outputPort: "Speaker (builtInSpeaker)",
            sampleRate: 48_000,
            ioBufferDurationSeconds: 512.0 / 48_000.0,
            channelCount: 1
        )
        let sessionEntry2 = AudioSessionSnapshot(
            timestamp: start.addingTimeInterval(600),
            trigger: "Route change (New device available)",
            category: "playAndRecord",
            mode: "default",
            options: ["mixWithOthers", "defaultToSpeaker", "allowBluetoothA2DP"],
            inputPort: "iPad Microphone (builtInMic)",
            outputPort: "AirPods (bluetoothA2DP)",
            sampleRate: 48_000,
            ioBufferDurationSeconds: 512.0 / 48_000.0,
            channelCount: 1
        )

        var snapshot = CaptureDiagnosticsSnapshot(
            startedAt: start,
            lastUpdatedAt: start.addingTimeInterval(1800),
            lastConfirmedCallbackAt: start.addingTimeInterval(1799.99),
            elapsedSeconds: 1800,
            renderedAudioSeconds: 1799.5,
            startupLatencySeconds: 0.045,
            timeSinceLastCallbackSeconds: 0.010,
            wasActiveOnSave: true,
            endedBySystem: false,
            captureState: .running,
            muted: false,
            voiceProcessingSetting: .off,
            voiceProcessingActive: false,
            audioUnitDiagnostics: AudioUnitDiagnostics(
                useVoiceProcessing: false,
                outputBusEnabled: false,
                silentOutputConfigured: false,
                silentOutputCallbackCount: 0,
                requestedMaxFramesPerSlice: 8192,
                maxFramesPerSliceSetStatus: 0,
                effectiveMaxFramesPerSlice: 4096
            ),
            format: PCMFormat(sampleRate: 48_000, channels: 1),
            callbackCount: 168_750,
            longestGapSeconds: 0.0142,
            gapsOverOneSecond: 0,
            callbackSizeSpread: CallbackSizeSpread(
                minFrames: 512,
                maxFrames: 512,
                lastFrames: 512,
                totalFrames: 168_750 * 512,
                callbackCount: 168_750,
                buckets: [CallbackSizeBucket(frames: 512, sampleRateHz: 48_000, count: 168_750)]
            ),
            silentInput: SilentInputStatistics(
                exactZeroCallbacks: 150,
                totalExactZeroSeconds: 1.60,
                currentExactZeroRunSeconds: 0,
                longestExactZeroRunSeconds: 1.60,
                runsOverOneSecond: 1
            ),
            renderErrorCount: 2,
            lastRenderError: -10863,
            lastRenderErrorAt: start.addingTimeInterval(500),
            oversizedBufferCount: 1,
            lastRejectedFrameCount: 9000,
            restartCount: 1,
            scheduledRetryCount: 2,
            cancelledRetryCount: 1,
            successfulRecoveryCount: 1,
            mediaResetCount: 0,
            categoryGuardCount: 1,
            categoryRepairSuccessCount: 1,
            categoryRepairFailureCount: 0,
            categoryRepairSuppressedCount: 0,
            preferredInputGuardSuppressedCount: 2,
            interruptions: [
                InterruptionEvent(timestamp: interruptionTime, reason: "Another app or call")
            ],
            backgroundIntervals: [
                BackgroundIntervalRecord(
                    startedAt: start.addingTimeInterval(10),
                    endedAt: start.addingTimeInterval(1800),
                    startMonotonicOffsetSeconds: 10,
                    endMonotonicOffsetSeconds: 1800,
                    durationSeconds: 1790,
                    callbackCount: 167_812,
                    renderedAudioSeconds: 1790,
                    longestGapSeconds: 0.0142,
                    gapsOverOneSecond: 0
                )
            ]
        )
        snapshot.appendSessionSnapshot(sessionEntry1)
        snapshot.appendSessionSnapshot(sessionEntry2)
        snapshot.recordOtherAudioSample(isPlaying: true, expectedSamples: 1, samplingGapSeconds: 1.0, currentAbsenceSeconds: 0)
        snapshot.recordOtherAudioSample(isPlaying: true, expectedSamples: 2, samplingGapSeconds: 1.0, currentAbsenceSeconds: 0)
        snapshot.recordOtherAudioSample(isPlaying: false, expectedSamples: 5, samplingGapSeconds: 3.0, currentAbsenceSeconds: 3.0)

        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(CaptureDiagnosticsSnapshot.self, from: encoded)
        XCTAssertEqual(decoded, snapshot)
        XCTAssertEqual(decoded.formattedElapsedTime(), "30:00")
        XCTAssertEqual(decoded.formattedLongestGap(), "14.2 ms")
        XCTAssertEqual(decoded.latestSession, sessionEntry2)
        XCTAssertEqual(decoded.sessionHistory.count, 2)

        let report = decoded.formattedReport(timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertTrue(report.contains("Verdict:"))
        XCTAssertTrue(report.contains("Total session duration (monotonic): 30:00"))
        XCTAssertTrue(report.contains("Rendered audio duration:"))
        XCTAssertTrue(report.contains("Startup latency (first callback): 45.0 ms"))
        XCTAssertTrue(report.contains("Longest uninterrupted time in background: 29:50"))
        XCTAssertTrue(report.contains("Voice processing: Off (active: Off)"))
        XCTAssertTrue(report.contains("Negotiated max frames per slice: 4096"))
        XCTAssertTrue(report.contains("Render errors: 2 (last OSStatus: -10863"))
        XCTAssertTrue(report.contains("Oversized buffers rejected: 1 (last rejected: 9000 fr)"))
        XCTAssertTrue(report.contains("Callback sizes: 512 fr (10.67 ms)"))
        XCTAssertTrue(report.contains("Callback size distribution: 512 fr (10.67 ms): 168750"))
        XCTAssertTrue(report.contains("Longest callback gap: 14.2 ms"))
        XCTAssertTrue(report.contains("Gaps over 1 second: 0"))
        XCTAssertTrue(report.contains("Exact-zero input (unmuted): 1.60 s"))
        XCTAssertTrue(report.contains("Silent-input fault: YES"))
        XCTAssertTrue(report.contains("Restarts: 1 (scheduled retries: 2, cancelled retries: 1, successful recoveries: 1)"))
        XCTAssertTrue(report.contains("Category guard drift triggers: 1 (repaired: 1, failed: 0, suppressed: 0)"))
        XCTAssertTrue(report.contains("Preferred-input loop guard suppressions: 2"))
        XCTAssertTrue(report.contains("Output port: AirPods (bluetoothA2DP)"))
        XCTAssertTrue(report.contains("IO buffer duration: 10.67 ms"))
        XCTAssertTrue(report.contains("Channel count: 1"))
        XCTAssertTrue(report.contains("Session & route history (2):"))
        XCTAssertTrue(report.contains("Activation"))
        XCTAssertTrue(report.contains("Route change (New device available)"))
    }

    func testSessionHistoryBoundsOldEntries() {
        var snapshot = CaptureDiagnosticsSnapshot()
        for i in 0..<10 {
            snapshot.appendSessionSnapshot(
                AudioSessionSnapshot(
                    trigger: "Event \(i)",
                    category: "playAndRecord",
                    mode: "default",
                    options: ["mixWithOthers"],
                    inputPort: "Built-in",
                    outputPort: "Speaker",
                    sampleRate: 48_000,
                    ioBufferDurationSeconds: 0.01067,
                    channelCount: 1
                ),
                maxEntries: 4
            )
        }
        XCTAssertEqual(snapshot.sessionHistory.count, 4)
        XCTAssertEqual(snapshot.droppedSessionHistoryCount, 6)
        XCTAssertEqual(snapshot.sessionHistory.first?.trigger, "Event 6")
        XCTAssertEqual(snapshot.latestSession?.trigger, "Event 9")
    }

    // A foreground gap or silence fault must not fail a clean 30-minute
    // background interval, and the numbers beside the verdict must match the evaluated background interval
    // while keeping session-wide faults in Details and Copy Results.
    func testForegroundOutageDoesNotFailCleanThirtyMinuteBackgroundVerdict() {
        let now = Date(timeIntervalSince1970: 1_767_600_000)
        let snap = CaptureDiagnosticsSnapshot(
            startedAt: now,
            endedAt: now.addingTimeInterval(1860),
            elapsedSeconds: 1860,
            renderedAudioSeconds: 1857.5,
            callbackCount: 174_000,
            // Foreground outage and foreground silent fault in session-wide counters:
            longestGapSeconds: 2.5,
            gapsOverOneSecond: 1,
            silentInput: SilentInputStatistics(
                exactZeroCallbacks: 150,
                totalExactZeroSeconds: 1.60,
                currentExactZeroRunSeconds: 0,
                longestExactZeroRunSeconds: 1.60,
                runsOverOneSecond: 1
            ),
            // Clean 30:10 unmuted background interval:
            backgroundIntervals: [
                BackgroundIntervalRecord(
                    startedAt: now.addingTimeInterval(40),
                    endedAt: now.addingTimeInterval(1850),
                    startMonotonicOffsetSeconds: 40,
                    endMonotonicOffsetSeconds: 1850,
                    durationSeconds: 1810,
                    callbackCount: 169_687,
                    renderedAudioSeconds: 1810,
                    mutedDurationSeconds: 0,
                    longestGapSeconds: 0.015,
                    gapsOverOneSecond: 0,
                    exactZeroUnmutedSeconds: 0,
                    longestExactZeroRunSeconds: 0,
                    exactZeroRunsOverOneSecond: 0
                ),
            ]
        )

        let verdict = snap.verdict()
        XCTAssertEqual(verdict.kind, .passed, "Foreground fault must not fail clean 30-minute background interval")

        // Numbers beside the verdict come from the same background interval as the verdict.
        XCTAssertEqual(snap.formattedVerdictBackgroundTime(), "30:10")
        XCTAssertEqual(snap.formattedVerdictLongestGap(), "15.0 ms")
        XCTAssertEqual(snap.verdictGapsOverOneSecond, 0)
        XCTAssertFalse(snap.verdictHasGapFault())
        XCTAssertEqual(snap.formattedVerdictSilentInputSummary(), "0.0 s")
        XCTAssertFalse(snap.verdictHasSilentInputFault)

        // Session-wide faults remain preserved in Copy Results.
        let report = snap.formattedReport(timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertTrue(report.contains("Verdict: Passed"), "Got:\n\(report)")
        XCTAssertTrue(report.contains("Longest callback gap: 15.0 ms"), "Got:\n\(report)")
        XCTAssertTrue(report.contains("Gaps over 1 second: 0"), "Got:\n\(report)")
        XCTAssertTrue(report.contains("Session longest callback gap: 2.50 s"), "Got:\n\(report)")
        XCTAssertTrue(report.contains("Session gaps over 1 second: 1"), "Got:\n\(report)")
        XCTAssertTrue(report.contains("Silent-input fault: YES"), "Got:\n\(report)")
    }
}
