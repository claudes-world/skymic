// SPDX-License-Identifier: MIT

import AVFoundation
import MicCapture
import MicLinkCore
import XCTest
@testable import MicLink

private final class StubNotificationDeliverer: NotificationDelivering {
    var authorizationRequestCount = 0
    var needsForegroundCount = 0
    var needsUserStartCount = 0
    var clearCount = 0

    func requestAuthorizationIfNeeded() {
        authorizationRequestCount += 1
    }

    func notifyNeedsForeground(completion: (@Sendable () -> Void)?) {
        needsForegroundCount += 1
        completion?()
    }

    func notifyNeedsUserStart(completion: (@Sendable () -> Void)?) {
        needsUserStartCount += 1
        completion?()
    }

    func clearNeedsForegroundNotification() {
        clearCount += 1
    }
}

private final class StubCaptureController: CaptureControlling {
    var format = PCMFormat(sampleRate: 48_000, channels: 1)
    var state: CaptureState = .off
    var onState: (@MainActor @Sendable (CaptureState) -> Void)?
    var onInterruption: (@MainActor @Sendable (InterruptionEvent) -> Void)?
    var onSessionSnapshot: (@MainActor @Sendable (AudioSessionSnapshot) -> Void)?
    var onNeedsForeground: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)?
    var onNeedsUserStart: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)?

    var muted = false
    var levelDBFS: Float = -20.0
    var voiceProcessingActive = false
    var voiceProcessingSilentOutputRender: Bool?
    var audioUnitDiagnostics: AudioUnitDiagnostics? = AudioUnitDiagnostics(
        useVoiceProcessing: false,
        outputBusEnabled: false,
        silentOutputConfigured: false,
        silentOutputCallbackCount: 0,
        requestedMaxFramesPerSlice: 8192,
        maxFramesPerSliceSetStatus: 0,
        effectiveMaxFramesPerSlice: 4096
    )
    var restartCount = 0
    var scheduledRetryCount = 0
    var cancelledRetryCount = 0
    var successfulRecoveryCount = 0
    var mediaResetCount = 0
    var categoryGuardCount = 0
    var categoryRepairSuccessCount = 0
    var categoryRepairFailureCount = 0
    var categoryRepairSuppressedCount = 0
    var lastCategoryRepairError: String?
    var preferredInputGuardSuppressedCount = 0
    var lastActivationError: String?
    var latestSessionSnapshot: AudioSessionSnapshot?
    var isSessionWanted = false
    var currentInputDescription = "Built-in Microphone"
    var isOtherAudioPlaying = false

    var nowNs: UInt64 = 10_000_000_000
    var appActive = true
    var startError: Error?
    var startResultState: CaptureState = .running
    var startCallCount = 0
    var stopCallCount = 0

    // Simulated metrics state
    private var sessionStartNs: UInt64?
    private var finalizedAtNs: UInt64?
    private var callbackCount: UInt64 = 0
    private var firstCallbackNs: UInt64?
    private var lastCallbackNs: UInt64?
    private var recordedLongestGapNs: UInt64 = 0
    private var recordedGapsOver1s: UInt64 = 0
    private var renderedAudioSeconds: Double = 0
    private var mutedAudioSeconds: Double = 0
    private var renderErrorCount: UInt64 = 0
    private var lastRenderError: Int32?
    private var lastRenderErrorNs: UInt64?
    private var oversizedBufferCount: UInt64 = 0
    private var lastRejectedFrameCount: UInt32?
    private var silentInput = SilentInputStatistics()

    // Background interval RT tracking
    private var bgEpoch: UInt64 = 0
    private var bgEnteredNs: UInt64 = 0
    private var bgExitedNs: UInt64?
    private var bgCallbackCount: UInt64 = 0
    private var bgLastCallbackNs: UInt64?
    private var bgRenderedAudioSeconds: Double = 0
    private var bgMutedAudioSeconds: Double = 0
    private var bgRecordedLongestGapNs: UInt64 = 0
    private var bgRecordedGapsOver1s: UInt64 = 0

    func currentMonotonicNs() -> UInt64 { nowNs }

    func advance(seconds: Double) {
        nowNs += UInt64(llround(seconds * 1_000_000_000.0))
    }

    func simulateGoodCallbacks(durationSeconds: Double, stepSeconds: Double = 512.0 / 48_000.0) {
        let count = max(1, Int((durationSeconds / stepSeconds).rounded()))
        let stepNs = UInt64(llround(stepSeconds * 1_000_000_000.0))
        for _ in 0..<count {
            nowNs += stepNs
            if firstCallbackNs == nil {
                firstCallbackNs = nowNs
            }
            if let prev = lastCallbackNs, nowNs >= prev {
                let gap = nowNs - prev
                if gap > recordedLongestGapNs { recordedLongestGapNs = gap }
                if gap > 1_000_000_000 { recordedGapsOver1s += 1 }
            }
            lastCallbackNs = nowNs
            callbackCount += 1
            renderedAudioSeconds += stepSeconds
            if muted {
                mutedAudioSeconds += stepSeconds
            }

            if bgEpoch > 0 && bgExitedNs == nil {
                if let bgPrev = bgLastCallbackNs, nowNs >= bgPrev {
                    let g = nowNs - bgPrev
                    if g > bgRecordedLongestGapNs { bgRecordedLongestGapNs = g }
                    if g > 1_000_000_000 { bgRecordedGapsOver1s += 1 }
                } else {
                    let g = nowNs >= bgEnteredNs ? min(stepNs, nowNs - bgEnteredNs) : 0
                    if g > bgRecordedLongestGapNs { bgRecordedLongestGapNs = g }
                }
                bgLastCallbackNs = nowNs
                bgCallbackCount += 1
                bgRenderedAudioSeconds += stepSeconds
                if muted {
                    bgMutedAudioSeconds += stepSeconds
                }
            }
        }
    }

    func simulateRenderError(status: Int32) {
        renderErrorCount += 1
        lastRenderError = status
        lastRenderErrorNs = nowNs
    }

    func markDidEnterBackground(at monotonicNs: UInt64?) {
        bgEpoch += 1
        bgEnteredNs = monotonicNs ?? nowNs
        bgExitedNs = nil
        bgCallbackCount = 0
        bgLastCallbackNs = nil
        bgRenderedAudioSeconds = 0
        bgMutedAudioSeconds = 0
        bgRecordedLongestGapNs = 0
        bgRecordedGapsOver1s = 0
    }

    func markWillEnterForeground(at monotonicNs: UInt64?) {
        if bgEpoch > 0 && bgExitedNs == nil {
            bgExitedNs = monotonicNs ?? nowNs
        }
    }

    func setAppActive(_ active: Bool) {
        appActive = active
    }

    func start(_ settings: CaptureSettings) throws {
        startCallCount += 1
        if !appActive {
            throw MicrophoneCaptureError.foregroundRequired
        }
        if let startError {
            throw startError
        }
        voiceProcessingActive = settings.voiceProcessing.isEnabled
        isSessionWanted = true
        sessionStartNs = nowNs
        finalizedAtNs = nil
        callbackCount = 0
        firstCallbackNs = nil
        lastCallbackNs = nil
        recordedLongestGapNs = 0
        recordedGapsOver1s = 0
        renderedAudioSeconds = 0
        mutedAudioSeconds = 0
        renderErrorCount = 0
        lastRenderError = nil
        lastRenderErrorNs = nil
        oversizedBufferCount = 0
        lastRejectedFrameCount = nil
        bgEpoch = 0
        bgEnteredNs = 0
        bgExitedNs = nil
        state = startResultState
        let sessionSnap = AudioSessionSnapshot(
            trigger: "Activation",
            category: "playAndRecord",
            mode: voiceProcessingActive ? "voiceChat" : "default",
            options: ["mixWithOthers", "defaultToSpeaker", "allowBluetoothA2DP"],
            inputPort: "iPad Microphone (builtInMic)",
            outputPort: "Speaker (builtInSpeaker)",
            sampleRate: 48_000,
            ioBufferDurationSeconds: 512.0 / 48_000.0,
            channelCount: 1
        )
        latestSessionSnapshot = sessionSnap
    }

    func apply(_ settings: CaptureSettings) {
        voiceProcessingActive = settings.voiceProcessing.isEnabled
    }

    func retryNow() {}

    func stop() {
        stopCallCount += 1
        isSessionWanted = false
        state = .off
        if finalizedAtNs == nil && sessionStartNs != nil {
            finalizedAtNs = nowNs
            if bgEpoch > 0 && bgExitedNs == nil {
                bgExitedNs = nowNs
            }
        }
    }

    func metricsSnapshot() -> CaptureMetricsSnapshot {
        let evalNs = finalizedAtNs ?? nowNs
        let outstandingNs: UInt64 = {
            guard let last = lastCallbackNs, evalNs >= last else { return 0 }
            return evalNs - last
        }()
        let effLongest = max(recordedLongestGapNs, outstandingNs)
        let effGaps = recordedGapsOver1s + (outstandingNs > 1_000_000_000 ? 1 : 0)
        let startupLatency: Double? = {
            guard let first = firstCallbackNs, let start = sessionStartNs, first >= start else { return nil }
            return Double(first - start) / 1e9
        }()

        let bgRT: BackgroundIntervalRTMetrics?
        if bgEpoch > 0 {
            let bgEval = bgExitedNs ?? evalNs
            let bgOut: UInt64 = {
                if let bgLast = bgLastCallbackNs, bgEval >= bgLast {
                    return bgEval - bgLast
                }
                return bgEval >= bgEnteredNs ? (bgEval - bgEnteredNs) : 0
            }()
            bgRT = BackgroundIntervalRTMetrics(
                epoch: bgEpoch,
                enteredNs: bgEnteredNs,
                callbackCount: bgCallbackCount,
                lastCallbackNs: bgLastCallbackNs,
                renderedAudioSeconds: bgRenderedAudioSeconds,
                mutedAudioSeconds: bgMutedAudioSeconds,
                longestGapSeconds: Double(max(bgRecordedLongestGapNs, bgOut)) / 1e9,
                gapsOverOneSecond: bgRecordedGapsOver1s + (bgOut > 1_000_000_000 ? 1 : 0),
                exactZeroUnmutedSeconds: 0,
                longestExactZeroRunSeconds: 0,
                exactZeroRunsOverOneSecond: 0
            )
        } else {
            bgRT = nil
        }

        return CaptureMetricsSnapshot(
            callbackCount: callbackCount,
            firstCallbackNs: firstCallbackNs,
            lastCallbackNs: lastCallbackNs,
            nowNs: evalNs,
            sessionStartNs: sessionStartNs,
            startupLatencySeconds: startupLatency,
            timeSinceLastCallbackSeconds: lastCallbackNs != nil ? Double(outstandingNs) / 1e9 : nil,
            longestGapSeconds: Double(effLongest) / 1e9,
            gapsOverOneSecond: effGaps,
            lastGapSeconds: callbackCount >= 2 ? 512.0 / 48_000.0 : nil,
            renderedAudioSeconds: renderedAudioSeconds,
            mutedAudioSeconds: mutedAudioSeconds,
            renderErrorCount: renderErrorCount,
            lastRenderError: lastRenderError,
            lastRenderErrorNs: lastRenderErrorNs,
            oversizedBufferCount: oversizedBufferCount,
            lastRejectedFrameCount: lastRejectedFrameCount,
            bufferCapacityFrames: 8192,
            silentOutputCallbackCount: 0,
            callbackSizeSpread: CallbackSizeSpread(
                minFrames: callbackCount > 0 ? 512 : 0,
                maxFrames: callbackCount > 0 ? 512 : 0,
                lastFrames: callbackCount > 0 ? 512 : 0,
                totalFrames: callbackCount * 512,
                callbackCount: callbackCount,
                buckets: callbackCount > 0 ? [CallbackSizeBucket(frames: 512, sampleRateHz: 48_000, count: callbackCount)] : []
            ),
            silentInput: silentInput,
            backgroundIntervalRT: bgRT
        )
    }
}

final class DiagnosticsStoreTests: XCTestCase {
    private func makeTempStore() -> (store: DiagnosticsStore, tempDir: URL, suiteName: String) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MicLinkTests-\(UUID().uuidString)", isDirectory: true)
        let fileURL = tempDir.appendingPathComponent("capture-results.json")
        let suiteName = "do.claude.skymic.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (DiagnosticsStore(fileURL: fileURL, userDefaults: defaults), tempDir, suiteName)
    }

    // Stop during an outstanding gap, followed by restoration of the saved report.
    @MainActor
    func testStopDuringOutstandingGapAndRestoreSavedReport() async throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let stub = StubCaptureController()
        let notifier = StubNotificationDeliverer()
        var wallDate = Date(timeIntervalSince1970: 1_767_200_000)

        let vm = CaptureViewModel(
            capture: stub,
            store: store,
            notifier: notifier,
            requestRecordPermission: { true },
            isApplicationActive: { true },
            nowDate: { wallDate },
            nowMonotonicNs: { stub.nowNs },
            installLifecycleObservers: false
        )

        vm.debugDisableTimers = true
        vm.start()
        await vm.waitForStartTaskForTesting()
        XCTAssertTrue(vm.isSessionActive)

        // 20 minutes of good callbacks in the background.
        vm.handleDidEnterBackground()
        stub.simulateGoodCallbacks(durationSeconds: 1200.0)
        wallDate = wallDate.addingTimeInterval(1200.0)
        vm.runSessionTimerTickForTesting()
        XCTAssertEqual(vm.snapshot.gapsOverOneSecond, 0)

        // 10 minutes pass with ZERO callbacks (permanent stall), then user taps Stop!
        stub.advance(seconds: 600.0)
        wallDate = wallDate.addingTimeInterval(600.0)
        vm.stop()

        XCTAssertEqual(vm.snapshot.gapsOverOneSecond, 1)
        XCTAssertEqual(vm.snapshot.longestGapSeconds, 600.0, accuracy: 0.1)
        XCTAssertEqual(vm.snapshot.verdict().kind, .failed)

        // Restore into a fresh DiagnosticsStore & ViewModel (simulating relaunch).
        let restoredStore = DiagnosticsStore(
            fileURL: tempDir.appendingPathComponent("capture-results.json"),
            userDefaults: UserDefaults(suiteName: suiteName)!
        )
        let restored = try XCTUnwrap(restoredStore.loadRestoredSnapshot())
        XCTAssertFalse(restored.endedBySystem)
        XCTAssertEqual(restored.gapsOverOneSecond, 1)
        XCTAssertEqual(restored.longestGapSeconds, 600.0, accuracy: 0.1)
        XCTAssertEqual(restored.verdict().kind, .failed)

        let report = restored.formattedReport(timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertTrue(report.contains("Failed — gap over 1 second"), "Got:\n\(report)")
        XCTAssertTrue(report.contains("Gaps over 1 second: 1"), "Got:\n\(report)")
    }

    // Permission granted while temporarily inactive.
    @MainActor
    func testPermissionGrantedWhileTemporarilyInactiveStartsWhenActiveAndCanBeCancelled() async throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        // Seed a completed previous session to verify it is NOT overwritten while Start is pending/failed!
        let previousSnapshot = CaptureDiagnosticsSnapshot(
            startedAt: Date(timeIntervalSince1970: 1_767_100_000),
            elapsedSeconds: 300,
            voiceProcessingSetting: .off,
            callbackCount: 28_000
        )
        store.saveSnapshot(previousSnapshot)

        let stub = StubCaptureController()
        let notifier = StubNotificationDeliverer()
        var isActive = true

        let vm = CaptureViewModel(
            capture: stub,
            store: store,
            notifier: notifier,
            requestRecordPermission: {
                // Simulate app becoming inactive while the permission sheet dismisses.
                isActive = false
                stub.appActive = false
                return true
            },
            isApplicationActive: { isActive },
            installLifecycleObservers: false
        )

        vm.debugDisableTimers = true
        vm.start()
        await vm.waitForStartTaskForTesting()

        // Must NOT be stuck in `.needsForeground` with `_wanted == false`; must hold cancellable pending Start
        // and preserve previous completed results!
        XCTAssertTrue(vm.hasPendingForegroundStart)
        XCTAssertNotEqual(vm.captureState, .needsForeground)
        XCTAssertEqual(stub.startCallCount, 0)
        XCTAssertEqual(notifier.authorizationRequestCount, 0, "Notification auth must not run during startup sequence")
        XCTAssertEqual(vm.snapshot.callbackCount, 28_000, "Previous completed results must remain intact")

        // Verify Stop cancels pending Start and immediately re-enables Start.
        vm.stop()
        XCTAssertFalse(vm.hasPendingForegroundStart)
        XCTAssertTrue(vm.canStart)
        XCTAssertEqual(vm.snapshot.callbackCount, 28_000)

        // Now tap Start again, become inactive during prompt, then become active -> must start automatically!
        isActive = true
        stub.appActive = true
        vm.start()
        await vm.waitForStartTaskForTesting()
        XCTAssertTrue(vm.hasPendingForegroundStart)

        isActive = true
        stub.appActive = true
        vm.handleDidBecomeActive()

        XCTAssertFalse(vm.hasPendingForegroundStart)
        XCTAssertEqual(stub.startCallCount, 1)
        XCTAssertEqual(vm.captureState, .running)
        vm.stop()
    }

    // Render errors force checkpoint and appear in Copy results without 1s gap.
    @MainActor
    func testRenderErrorsForceCheckpointAndAppearInReportWithoutOneSecondGap() async throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let stub = StubCaptureController()
        let notifier = StubNotificationDeliverer()
        let vm = CaptureViewModel(
            capture: stub,
            store: store,
            notifier: notifier,
            requestRecordPermission: { true },
            isApplicationActive: { true },
            installLifecycleObservers: false
        )

        vm.debugDisableTimers = true
        vm.start()
        await vm.waitForStartTaskForTesting()
        stub.simulateGoodCallbacks(durationSeconds: 1.0)
        stub.simulateRenderError(status: -10863)
        stub.simulateGoodCallbacks(durationSeconds: 1.0)

        // Single timer tick (not a 5th tick) MUST still force persist because renderErrorCount changed!
        vm.runSessionTimerTickForTesting()

        let saved = try XCTUnwrap(store.loadSnapshot())
        XCTAssertEqual(saved.renderErrorCount, 1)
        XCTAssertEqual(saved.lastRenderError, -10863)
        XCTAssertNotNil(saved.lastRenderErrorAt)
        XCTAssertEqual(saved.gapsOverOneSecond, 0)

        let report = saved.formattedReport()
        XCTAssertTrue(report.contains("Render errors: 1 (last OSStatus: -10863"))
        vm.stop()
    }

    // A completed foreground session followed by a shorter background interval.
    @MainActor
    func testCompletedForegroundSessionFollowedByShorterBackgroundInterval() async throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let stub = StubCaptureController()
        let notifier = StubNotificationDeliverer()
        var wallDate = Date(timeIntervalSince1970: 1_767_300_000)

        let vm = CaptureViewModel(
            capture: stub,
            store: store,
            notifier: notifier,
            requestRecordPermission: { true },
            isApplicationActive: { true },
            nowDate: { wallDate },
            nowMonotonicNs: { stub.nowNs },
            installLifecycleObservers: false
        )

        vm.debugDisableTimers = true
        vm.start()
        await vm.waitForStartTaskForTesting()

        // 25 minutes in the foreground (good callbacks).
        stub.simulateGoodCallbacks(durationSeconds: 1500.0)
        wallDate = wallDate.addingTimeInterval(1500.0)
        vm.runSessionTimerTickForTesting()

        // Switch to background for 10 minutes (shorter than 30 min target).
        vm.handleDidEnterBackground()
        stub.simulateGoodCallbacks(durationSeconds: 600.0)
        wallDate = wallDate.addingTimeInterval(600.0)
        vm.runSessionTimerTickForTesting()

        // Return to foreground and Stop (total session = 35:00, background = 10:00).
        vm.handleWillEnterForeground()
        vm.stop()

        XCTAssertEqual(vm.snapshot.elapsedSeconds, 2100.0, accuracy: 0.5)
        XCTAssertEqual(vm.snapshot.longestUninterruptedBackgroundSeconds, 600.0, accuracy: 0.5)
        XCTAssertEqual(vm.snapshot.backgroundEvents.count, 2)
        XCTAssertEqual(vm.snapshot.backgroundEvents.first?.kind, .enteredBackground)
        XCTAssertEqual(vm.snapshot.backgroundEvents.last?.kind, .returnedToForeground)
        XCTAssertEqual(vm.snapshot.backgroundIntervals.count, 1)

        // Must be `.tooShort` (NOT `.passed` even though total elapsed is 35 min, and NOT `.failed`!).
        let verdict = vm.snapshot.verdict()
        XCTAssertEqual(verdict.kind, .tooShort)
        XCTAssertTrue(verdict.summary.localizedCaseInsensitiveContains("10:00"))
        XCTAssertTrue(verdict.summary.localizedCaseInsensitiveContains("not a failure"))
    }

    // Changing Voice Processing picker while stopped must NOT change previous session's saved setting.
    @MainActor
    func testChangingVoiceProcessingWhileStoppedDoesNotModifyPreviousSessionSnapshot() async throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let stub = StubCaptureController()
        let notifier = StubNotificationDeliverer()
        let vm = CaptureViewModel(
            capture: stub,
            store: store,
            notifier: notifier,
            requestRecordPermission: { true },
            isApplicationActive: { true },
            installLifecycleObservers: false
        )

        vm.debugDisableTimers = true
        vm.voiceProcessing = .off
        vm.start()
        await vm.waitForStartTaskForTesting()
        stub.simulateGoodCallbacks(durationSeconds: 2.0)
        vm.stop()

        XCTAssertEqual(vm.snapshot.voiceProcessingSetting, .off)

        // Now toggle Voice Processing to On while stopped.
        vm.voiceProcessing = .on
        XCTAssertEqual(store.loadVoiceProcessing(), .on)
        // Previous completed session MUST still record `.off`!
        XCTAssertEqual(vm.snapshot.voiceProcessingSetting, .off)
        XCTAssertTrue(vm.snapshot.formattedReport().contains("Voice processing: Off"))
        let savedOnDisk = try XCTUnwrap(store.loadSnapshot())
        XCTAssertEqual(savedOnDisk.voiceProcessingSetting, .off)
    }

    // Honest unexpected termination copy & persistence error reporting.
    func testPersistedResultsSurviveUnexpectedTerminationAndReportWriteErrors() throws {
        let (store, tempDir, suiteName) = makeTempStore()
        let fileURL = tempDir.appendingPathComponent("capture-results.json")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        XCTAssertEqual(store.loadVoiceProcessing(), .off)

        // Legacy stored "auto" value must cleanly fall back to Off.
        UserDefaults(suiteName: suiteName)!.set("auto", forKey: "do.claude.skymic.voiceProcessing")
        XCTAssertEqual(store.loadVoiceProcessing(), .off)

        let started = Date(timeIntervalSince1970: 1_767_100_000)
        var saved = CaptureDiagnosticsSnapshot(
            startedAt: started,
            lastUpdatedAt: started.addingTimeInterval(620),
            lastConfirmedCallbackAt: started.addingTimeInterval(619.99),
            elapsedSeconds: 620,
            renderedAudioSeconds: 619.9,
            wasActiveOnSave: true,
            captureState: .running,
            muted: true,
            voiceProcessingSetting: .off,
            voiceProcessingActive: false,
            format: PCMFormat(sampleRate: 48_000, channels: 1),
            callbackCount: 58_125,
            longestGapSeconds: 1.35,
            gapsOverOneSecond: 1,
            callbackSizeSpread: CallbackSizeSpread(
                minFrames: 512,
                maxFrames: 512,
                lastFrames: 512,
                totalFrames: 58_125 * 512,
                callbackCount: 58_125,
                buckets: [CallbackSizeBucket(frames: 512, sampleRateHz: 48_000, count: 58_125)]
            ),
            silentInput: SilentInputStatistics(
                exactZeroCallbacks: 100,
                totalExactZeroSeconds: 1.07,
                currentExactZeroRunSeconds: 0,
                longestExactZeroRunSeconds: 1.07,
                runsOverOneSecond: 1
            ),
            restartCount: 2,
            mediaResetCount: 1,
            categoryGuardCount: 0,
            preferredInputGuardSuppressedCount: 1,
            interruptions: [
                InterruptionEvent(timestamp: started.addingTimeInterval(300), reason: "Another app or call"),
            ]
        )
        saved.appendSessionSnapshot(AudioSessionSnapshot(
            timestamp: started,
            trigger: "Activation",
            category: "playAndRecord",
            mode: "default",
            options: ["mixWithOthers", "defaultToSpeaker", "allowBluetoothA2DP"],
            inputPort: "iPad Microphone (builtInMic)",
            outputPort: "Speaker (builtInSpeaker)",
            sampleRate: 48_000,
            ioBufferDurationSeconds: 512.0 / 48_000.0,
            channelCount: 1
        ))
        saved.recordOtherAudioSample(isPlaying: true)
        XCTAssertNil(store.saveSnapshot(saved))

        // Simulate relaunch after unexpected termination.
        let reloadedStore = DiagnosticsStore(fileURL: fileURL, userDefaults: UserDefaults(suiteName: suiteName)!)
        let restored = try XCTUnwrap(reloadedStore.loadRestoredSnapshot())

        XCTAssertTrue(restored.endedBySystem)
        XCTAssertFalse(restored.wasActiveOnSave)
        XCTAssertEqual(restored.captureState, .off)
        XCTAssertEqual(restored.elapsedSeconds, 620, accuracy: 1e-6)
        XCTAssertEqual(restored.callbackCount, 58_125)
        XCTAssertEqual(restored.longestGapSeconds, 1.35, accuracy: 1e-6)
        XCTAssertEqual(restored.gapsOverOneSecond, 1)
        XCTAssertNotNil(restored.lastConfirmedCallbackAt)
        XCTAssertTrue(restored.formattedReport().contains("Session ended unexpectedly; results through last checkpoint."))

        // Verify persistence errors are returned instead of silently swallowed.
        // Point fileURL at a path inside a regular file so directory creation/write fails.
        let blockingFile = tempDir.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blockingFile)
        let brokenStore = DiagnosticsStore(
            fileURL: blockingFile.appendingPathComponent("capture-results.json"),
            userDefaults: UserDefaults(suiteName: suiteName)!
        )
        XCTAssertNotNil(brokenStore.saveSnapshot(saved))
        XCTAssertNotNil(brokenStore.lastPersistenceError)
    }

    func testMicrophoneCaptureInitialStateAndMuteToggle() {
        let capture = MicrophoneCapture()
        XCTAssertEqual(capture.state, .off)
        XCTAssertFalse(capture.muted)
        capture.muted = true
        XCTAssertTrue(capture.muted)
        capture.muted = false
        XCTAssertFalse(capture.muted)
        XCTAssertEqual(capture.categoryGuardCount, 0)
    }

    // Verify Info.plist AND PrivacyInfo.xcprivacy (app + embedded LiveKitWebRTC) inside compiled app bundle.
    func testInfoPlistAndPrivacyManifestContainRequiredKeys() throws {
        let bundle = Bundle(for: CaptureViewModel.self)
        XCTAssertEqual(bundle.bundleIdentifier, "do.claude.skymic")
        XCTAssertEqual(bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "SkyMic")
        let bgModes = bundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        XCTAssertEqual(bgModes, ["audio"])
        let micText = try XCTUnwrap(bundle.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String)
        XCTAssertFalse(micText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(micText.localizedCaseInsensitiveContains("Tailscale"))
        XCTAssertNil(
            bundle.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription"),
            "Linked app communicates strictly over Tailscale VPN (utun) and must not declare an unused local network prompt"
        )
        let cameraText = try XCTUnwrap(
            bundle.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String,
            "Apple requires NSCameraUsageDescription because WebRTC includes camera code"
        )
        XCTAssertTrue(cameraText.localizedCaseInsensitiveContains("does not use the camera"))
        XCTAssertNil(
            bundle.object(forInfoDictionaryKey: "CFBundleURLTypes"),
            "Linked app does not register an unused URL scheme"
        )
        XCTAssertEqual(
            bundle.object(forInfoDictionaryKey: "ITSAppUsesNonExemptEncryption") as? Bool,
            false,
            "Export compliance must declare ITSAppUsesNonExemptEncryption = false (docs/ENCRYPTION.md)"
        )
        let hasIcons = (bundle.object(forInfoDictionaryKey: "CFBundleIcons") != nil)
            || (bundle.object(forInfoDictionaryKey: "CFBundleIcons~ipad") != nil)
        XCTAssertTrue(hasIcons, "Compiled app bundle Info.plist must contain CFBundleIcons for App Store / TestFlight upload")

        // Verify app PrivacyInfo.xcprivacy is bundled and declares UserDefaults + SystemBootTime.
        let manifestURL = try XCTUnwrap(bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let manifestData = try Data(contentsOf: manifestURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: manifestData, format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        let apiTypes = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let byType = Dictionary(uniqueKeysWithValues: apiTypes.compactMap { entry -> (String, [String])? in
            guard let key = entry["NSPrivacyAccessedAPIType"] as? String,
                  let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String] else { return nil }
            return (key, reasons)
        })
        XCTAssertEqual(byType["NSPrivacyAccessedAPICategoryUserDefaults"], ["CA92.1"])
        XCTAssertEqual(byType["NSPrivacyAccessedAPICategorySystemBootTime"], ["35F9.1"])

        // Verify embedded LiveKitWebRTC.framework ships its own PrivacyInfo.xcprivacy covering SystemBootTime + FileTimestamp.
        let rtcManifestURL = try XCTUnwrap(
            bundle.privateFrameworksURL?
                .appendingPathComponent("LiveKitWebRTC.framework/PrivacyInfo.xcprivacy")
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: rtcManifestURL.path))
        let rtcManifestData = try Data(contentsOf: rtcManifestURL)
        let rtcPlist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: rtcManifestData, format: nil) as? [String: Any]
        )
        XCTAssertEqual(rtcPlist["NSPrivacyTracking"] as? Bool, false)
        let rtcApiTypes = try XCTUnwrap(rtcPlist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let rtcByType = Dictionary(uniqueKeysWithValues: rtcApiTypes.compactMap { entry -> (String, [String])? in
            guard let key = entry["NSPrivacyAccessedAPIType"] as? String,
                  let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String] else { return nil }
            return (key, reasons)
        })
        XCTAssertEqual(rtcByType["NSPrivacyAccessedAPICategorySystemBootTime"], ["35F9.1", "8FFB.1"])
        XCTAssertEqual(rtcByType["NSPrivacyAccessedAPICategoryFileTimestamp"], ["C617.1"])
    }

    // A muted 30-minute background run must not receive Passed,
    // and mute history must survive Stop and disk restoration.
    @MainActor
    func testMutedThirtyMinuteBackgroundRunCannotPassAndPreservesMuteHistoryAfterStop() async throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let stub = StubCaptureController()
        let notifier = StubNotificationDeliverer()
        var wallDate = Date(timeIntervalSince1970: 1_767_400_000)

        let vm = CaptureViewModel(
            capture: stub,
            store: store,
            notifier: notifier,
            requestRecordPermission: { true },
            isApplicationActive: { true },
            nowDate: { wallDate },
            nowMonotonicNs: { stub.nowNs },
            installLifecycleObservers: false
        )

        vm.debugDisableTimers = true
        vm.start()
        await vm.waitForStartTaskForTesting()
        stub.simulateGoodCallbacks(durationSeconds: 1.0)
        wallDate = wallDate.addingTimeInterval(1.0)
        vm.runSessionTimerTickForTesting()

        // Mute, enter background, run 30:15 while muted, return to foreground, and Stop.
        vm.setMute(true)
        XCTAssertTrue(vm.muted)
        vm.handleDidEnterBackground()
        stub.simulateGoodCallbacks(durationSeconds: 1815.0)
        wallDate = wallDate.addingTimeInterval(1815.0)
        vm.runSessionTimerTickForTesting()
        vm.handleWillEnterForeground()
        vm.stop()

        // Mute history MUST survive Stop even though active mute is cleared.
        XCTAssertFalse(vm.snapshot.muted)
        XCTAssertTrue(vm.snapshot.wasMutedDuringSession)
        XCTAssertEqual(vm.snapshot.mutedDurationSeconds, 1815.0, accuracy: 1.0)
        XCTAssertEqual(vm.snapshot.backgroundIntervals.first?.mutedDurationSeconds ?? 0, 1815.0, accuracy: 1.0)
        XCTAssertEqual(vm.snapshot.backgroundIntervals.first?.unmutedDurationSeconds ?? -1, 0.0, accuracy: 1.0)

        let verdict = vm.snapshot.verdict()
        XCTAssertEqual(verdict.kind, .tooShort, "Muted 30-minute run must not pass or fail")
        XCTAssertTrue(verdict.summary.localizedCaseInsensitiveContains("muted"), "Got: \(verdict.summary)")
        XCTAssertTrue(verdict.summary.localizedCaseInsensitiveContains("not a failure"), "Got: \(verdict.summary)")

        // Reload from disk and verify mute history and verdict persist.
        let reloaded = try XCTUnwrap(store.loadRestoredSnapshot())
        XCTAssertTrue(reloaded.wasMutedDuringSession)
        XCTAssertEqual(reloaded.mutedDurationSeconds, 1815.0, accuracy: 1.0)
        XCTAssertEqual(reloaded.verdict().kind, .tooShort)
    }

    // Restoring an unexpectedly terminated session after 30:05
    // must report Incomplete instead of Passed while preserving all measured numbers.
    func testUnexpectedTerminationAtThirtyMinutesReportsIncompleteInsteadOfPassed() throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let started = Date(timeIntervalSince1970: 1_767_500_000)
        let checkpoint = CaptureDiagnosticsSnapshot(
            startedAt: started,
            lastUpdatedAt: started.addingTimeInterval(1820),
            lastConfirmedCallbackAt: started.addingTimeInterval(1819.99),
            elapsedSeconds: 1820,
            renderedAudioSeconds: 1820,
            wasActiveOnSave: true,
            endedBySystem: false,
            captureState: .running,
            callbackCount: 170_625,
            longestGapSeconds: 0.015,
            gapsOverOneSecond: 0,
            backgroundIntervals: [
                BackgroundIntervalRecord(
                    startedAt: started.addingTimeInterval(15),
                    endedAt: nil,
                    startMonotonicOffsetSeconds: 15,
                    endMonotonicOffsetSeconds: nil,
                    durationSeconds: 1805,
                    callbackCount: 169_218,
                    renderedAudioSeconds: 1805,
                    mutedDurationSeconds: 0,
                    longestGapSeconds: 0.015,
                    gapsOverOneSecond: 0
                ),
            ]
        )
        XCTAssertNil(store.saveSnapshot(checkpoint))

        let restored = try XCTUnwrap(store.loadRestoredSnapshot())
        XCTAssertTrue(restored.endedBySystem)
        let verdict = restored.verdict()
        XCTAssertEqual(verdict.kind, .incomplete, "Unexpected termination must take precedence over Passed")
        XCTAssertEqual(
            verdict.summary,
            "Incomplete — session ended unexpectedly; results through last checkpoint."
        )
        // All measured numbers preserved.
        XCTAssertEqual(restored.longestUninterruptedBackgroundSeconds, 1805, accuracy: 1e-6)
        XCTAssertEqual(restored.callbackCount, 170_625)
        XCTAssertEqual(restored.longestGapSeconds, 0.015, accuracy: 1e-6)
        XCTAssertEqual(restored.gapsOverOneSecond, 0)
    }

    // Previous completed results must survive in memory and on disk
    // until the new session receives its first real audio callback; pending diagnostics stay separate.
    @MainActor
    func testPreviousCompletedResultsSurviveUntilFirstRealAudioCallback() async throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let started = Date(timeIntervalSince1970: 1_767_600_000)
        let previousPassed = CaptureDiagnosticsSnapshot(
            startedAt: started,
            endedAt: started.addingTimeInterval(1830),
            lastUpdatedAt: started.addingTimeInterval(1830),
            elapsedSeconds: 1830,
            renderedAudioSeconds: 1830,
            wasActiveOnSave: false,
            captureState: .off,
            callbackCount: 171_562,
            longestGapSeconds: 0.014,
            gapsOverOneSecond: 0,
            backgroundIntervals: [
                BackgroundIntervalRecord(
                    startedAt: started.addingTimeInterval(10),
                    endedAt: started.addingTimeInterval(1820),
                    startMonotonicOffsetSeconds: 10,
                    endMonotonicOffsetSeconds: 1820,
                    durationSeconds: 1810,
                    callbackCount: 169_687,
                    renderedAudioSeconds: 1810,
                    longestGapSeconds: 0.014,
                    gapsOverOneSecond: 0
                ),
            ]
        )
        XCTAssertNil(store.saveSnapshot(previousPassed))

        let stub = StubCaptureController()
        // Simulate Start scheduling an immediate retry (`.recovering`) with 0 callbacks delivered.
        stub.startResultState = .recovering
        let notifier = StubNotificationDeliverer()
        let vm = CaptureViewModel(
            capture: stub,
            store: store,
            notifier: notifier,
            requestRecordPermission: { true },
            isApplicationActive: { true },
            installLifecycleObservers: false
        )

        XCTAssertEqual(vm.snapshot.verdict().kind, .passed)
        XCTAssertEqual(vm.snapshot.callbackCount, 171_562)

        vm.debugDisableTimers = true
        vm.start()
        await vm.waitForStartTaskForTesting()
        XCTAssertTrue(vm.isSessionActive)
        XCTAssertEqual(vm.captureState, .recovering)
        XCTAssertNotNil(vm.pendingSessionSnapshot)

        // Previous completed Passed result MUST remain untouched in memory and on disk.
        XCTAssertEqual(vm.snapshot.callbackCount, 171_562)
        XCTAssertEqual(vm.snapshot.verdict().kind, .passed)
        XCTAssertEqual(store.loadSnapshot()?.callbackCount, 171_562)

        // Scheduled retry fails without ever delivering a real callback.
        stub.isSessionWanted = false
        stub.state = .hardwareFailure("Audio unit stopped immediately after start.")
        stub.lastActivationError = "Audio unit stopped immediately after start."
        stub.onState?(.hardwareFailure("Audio unit stopped immediately after start."))

        XCTAssertFalse(vm.isSessionActive)
        XCTAssertEqual(vm.snapshot.callbackCount, 171_562)
        XCTAssertEqual(vm.snapshot.verdict().kind, .passed)
        XCTAssertEqual(store.loadSnapshot()?.callbackCount, 171_562)
        XCTAssertEqual(vm.pendingSessionSnapshot?.captureState, .hardwareFailure("Audio unit stopped immediately after start."))

        // Starting again and delivering a real audio callback finally promotes the new session.
        stub.startResultState = .starting
        vm.start()
        await vm.waitForStartTaskForTesting()
        XCTAssertEqual(vm.snapshot.callbackCount, 171_562)

        stub.simulateGoodCallbacks(durationSeconds: 1.0)
        stub.state = .running
        stub.onState?(.running)

        XCTAssertNil(vm.pendingSessionSnapshot)
        XCTAssertGreaterThan(vm.snapshot.callbackCount, 0)
        XCTAssertLessThan(vm.snapshot.callbackCount, 171_562)
        XCTAssertEqual(store.loadSnapshot()?.callbackCount, vm.snapshot.callbackCount)
        vm.stop()
    }

    // Other-audio reporting: missing sampling time must be tracked separately
    // and never counted as observed absence of other audio.
    @MainActor
    func testMissingSamplingIntervalsDoNotCountAsObservedOtherAudioAbsence() async throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let stub = StubCaptureController()
        stub.isOtherAudioPlaying = true
        let notifier = StubNotificationDeliverer()
        var wallDate = Date(timeIntervalSince1970: 1_767_700_000)

        let vm = CaptureViewModel(
            capture: stub,
            store: store,
            notifier: notifier,
            requestRecordPermission: { true },
            isApplicationActive: { true },
            nowDate: { wallDate },
            nowMonotonicNs: { stub.nowNs },
            installLifecycleObservers: false
        )

        vm.debugDisableTimers = true
        vm.start()
        await vm.waitForStartTaskForTesting()
        stub.simulateGoodCallbacks(durationSeconds: 1.0)
        wallDate = wallDate.addingTimeInterval(1.0)
        vm.runSessionTimerTickForTesting()
        XCTAssertEqual(vm.snapshot.otherAudioLongestObservedAbsenceSeconds, 0, accuracy: 1e-6)

        // 10s missing sampling gap while both surrounding samples report other audio playing.
        stub.simulateGoodCallbacks(durationSeconds: 10.0)
        wallDate = wallDate.addingTimeInterval(10.0)
        vm.runSessionTimerTickForTesting()

        XCTAssertEqual(vm.snapshot.otherAudioMissingIntervalCount, 1)
        XCTAssertEqual(vm.snapshot.otherAudioMissingSamplingSeconds, 10.0, accuracy: 0.1)
        XCTAssertEqual(vm.snapshot.otherAudioLongestSamplingGapSeconds, 10.0, accuracy: 0.1)
        XCTAssertEqual(
            vm.snapshot.otherAudioLongestObservedAbsenceSeconds,
            0.0,
            accuracy: 1e-6,
            "Missing sampling interval between two playing samples must not count as observed absence"
        )

        // 8s missing sampling gap followed by 3 consecutive negative samples 1s apart (2s observed absence),
        // then 6s missing sampling gap followed by a playing sample.
        stub.simulateGoodCallbacks(durationSeconds: 8.0)
        wallDate = wallDate.addingTimeInterval(8.0)
        stub.isOtherAudioPlaying = false
        vm.runSessionTimerTickForTesting() // negative #1
        stub.simulateGoodCallbacks(durationSeconds: 1.0)
        wallDate = wallDate.addingTimeInterval(1.0)
        vm.runSessionTimerTickForTesting() // negative #2 (1s observed absence)
        stub.simulateGoodCallbacks(durationSeconds: 1.0)
        wallDate = wallDate.addingTimeInterval(1.0)
        vm.runSessionTimerTickForTesting() // negative #3 (2s observed absence)

        stub.simulateGoodCallbacks(durationSeconds: 6.0)
        wallDate = wallDate.addingTimeInterval(6.0)
        stub.isOtherAudioPlaying = true
        vm.runSessionTimerTickForTesting() // playing again after 6s missing gap

        XCTAssertEqual(vm.snapshot.otherAudioMissingIntervalCount, 3)
        XCTAssertEqual(vm.snapshot.otherAudioMissingSamplingSeconds, 24.0, accuracy: 0.25)
        XCTAssertEqual(
            vm.snapshot.otherAudioLongestObservedAbsenceSeconds,
            2.0,
            accuracy: 0.1,
            "Observed absence must accumulate only across actual consecutive negative observations"
        )
        XCTAssertTrue(vm.snapshot.formattedReport().contains("missing sampling time:"))
        vm.stop()
    }

    // A new run must show its own numbers, verdict, and copied report
    // from the moment Start is tapped, including when it never receives audio and after Stop,
    // while leaving the previous completed result untouched on disk.
    @MainActor
    func testNewRunDisplaysOwnMetricsAndVerdictFromStartThroughZeroCallbackStop() async throws {
        let (store, tempDir, suiteName) = makeTempStore()
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let previousStart = Date(timeIntervalSince1970: 1_767_800_000)
        let previousPassed = CaptureDiagnosticsSnapshot(
            startedAt: previousStart,
            endedAt: previousStart.addingTimeInterval(1830),
            lastUpdatedAt: previousStart.addingTimeInterval(1830),
            elapsedSeconds: 1830,
            renderedAudioSeconds: 1830,
            wasActiveOnSave: false,
            captureState: .off,
            callbackCount: 171_562,
            longestGapSeconds: 0.014,
            gapsOverOneSecond: 0,
            backgroundIntervals: [
                BackgroundIntervalRecord(
                    startedAt: previousStart.addingTimeInterval(10),
                    endedAt: previousStart.addingTimeInterval(1820),
                    startMonotonicOffsetSeconds: 10,
                    endMonotonicOffsetSeconds: 1820,
                    durationSeconds: 1810,
                    callbackCount: 169_687,
                    renderedAudioSeconds: 1810,
                    longestGapSeconds: 0.014,
                    gapsOverOneSecond: 0
                ),
            ]
        )
        XCTAssertNil(store.saveSnapshot(previousPassed))

        let stub = StubCaptureController()
        stub.startResultState = .starting
        let notifier = StubNotificationDeliverer()
        var wallDate = Date(timeIntervalSince1970: 1_767_900_000)
        var releasePermission: CheckedContinuation<Bool, Never>?

        let vm = CaptureViewModel(
            capture: stub,
            store: store,
            notifier: notifier,
            requestRecordPermission: {
                await withCheckedContinuation { continuation in
                    releasePermission = continuation
                }
            },
            isApplicationActive: { true },
            nowDate: { wallDate },
            nowMonotonicNs: { stub.nowNs },
            installLifecycleObservers: false
        )

        // Before Start, the restored completed Passed result is shown.
        XCTAssertEqual(vm.displayedSnapshot.callbackCount, 171_562)
        XCTAssertEqual(vm.displayedSnapshot.formattedVerdictBackgroundTime(), "30:10")
        XCTAssertEqual(vm.verdict.kind, .passed)
        XCTAssertEqual(vm.formattedElapsedTime, "30:30")

        vm.debugDisableTimers = true
        // Immediately upon tapping Start (before permission even completes), the new run's own
        // numbers and verdict must be shown, never the previous Passed result.
        vm.start()
        XCTAssertEqual(vm.displayedSnapshot.callbackCount, 0)
        XCTAssertEqual(vm.displayedSnapshot.formattedVerdictBackgroundTime(), "00:00")
        XCTAssertEqual(vm.formattedElapsedTime, "00:00")
        XCTAssertEqual(vm.verdict.kind, .tooShort)
        XCTAssertEqual(store.loadSnapshot()?.callbackCount, 171_562)
        XCTAssertEqual(store.loadSnapshot()?.verdict().kind, .passed)

        // Grant permission and let capture start with ZERO callbacks.
        let permDeadline = Date().addingTimeInterval(15.0)
        while releasePermission == nil && Date() < permDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let permissionCont = try XCTUnwrap(releasePermission, "startTask must reach requestRecordPermission")
        releasePermission = nil
        permissionCont.resume(returning: true)
        await vm.waitForStartTaskForTesting()
        XCTAssertTrue(vm.isSessionActive)

        // Advance 5 seconds with zero audio callbacks.
        stub.advance(seconds: 5.0)
        wallDate = wallDate.addingTimeInterval(5.0)
        vm.runSessionTimerTickForTesting()

        XCTAssertEqual(vm.displayedSnapshot.callbackCount, 0)
        XCTAssertEqual(vm.displayedSnapshot.formattedVerdictBackgroundTime(), "00:00")
        XCTAssertEqual(vm.displayedSnapshot.formattedVerdictLongestGap(), "No callbacks")
        XCTAssertEqual(vm.formattedElapsedTime, "00:05")
        XCTAssertEqual(vm.verdict.kind, .failed)
        vm.copyResults()
        let activeCopiedReport = try XCTUnwrap(UIPasteboard.general.string)
        XCTAssertTrue(activeCopiedReport.contains("Failed — no audio callbacks received."), "Got:\n\(activeCopiedReport)")
        XCTAssertFalse(activeCopiedReport.contains("Passed —"), "Previous Passed report must not be copied for active new run")
        XCTAssertEqual(store.loadSnapshot()?.callbackCount, 171_562)
        XCTAssertEqual(store.loadSnapshot()?.verdict().kind, .passed)

        // Stop the zero-callback run: must display THIS attempt's Failed verdict and metrics,
        // while keeping the previous completed Passed result untouched on disk.
        vm.stop()
        XCTAssertFalse(vm.isSessionActive)
        XCTAssertEqual(vm.displayedSnapshot.callbackCount, 0)
        XCTAssertEqual(vm.displayedSnapshot.formattedVerdictBackgroundTime(), "00:00")
        XCTAssertEqual(vm.displayedSnapshot.formattedVerdictLongestGap(), "No callbacks")
        XCTAssertEqual(vm.formattedElapsedTime, "00:05")
        XCTAssertEqual(vm.verdict.kind, .failed)
        vm.copyResults()
        let stoppedCopiedReport = try XCTUnwrap(UIPasteboard.general.string)
        XCTAssertTrue(stoppedCopiedReport.contains("Failed — no audio callbacks received."), "Got:\n\(stoppedCopiedReport)")
        XCTAssertFalse(stoppedCopiedReport.contains("Passed —"), "Previous Passed report must not be copied after zero-callback Stop")

        let savedOnDisk = try XCTUnwrap(store.loadSnapshot())
        XCTAssertEqual(savedOnDisk.callbackCount, 171_562)
        XCTAssertEqual(savedOnDisk.verdict().kind, .passed)
    }
}
