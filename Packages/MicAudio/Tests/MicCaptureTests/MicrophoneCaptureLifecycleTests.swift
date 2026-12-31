// SPDX-License-Identifier: MIT

import AudioToolbox
import AVFoundation
import CMicCaptureRT
import XCTest
@testable import MicCapture
import MicLinkCore

private final class TestMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _nowNs: UInt64

    init(startNs: UInt64 = 10_000_000_000) {
        self._nowNs = startNs
    }

    var nowNs: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _nowNs
    }

    func advance(seconds: Double) {
        lock.lock()
        _nowNs += UInt64(llround(seconds * 1_000_000_000.0))
        lock.unlock()
    }

    func advance(ns: UInt64) {
        lock.lock()
        _nowNs += ns
        lock.unlock()
    }
}

private final class FakeBackgroundTaskController: BackgroundTaskControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _beginCount = 0
    private var _endCount = 0
    private var _isActive = false
    private var _lastName: String?
    private var _expirationHandler: (@Sendable () -> Void)?
    private var _deferCompletions = false
    private var _shouldGrant = true
    private var _pendingCompletions: [@Sendable (Bool) -> Void] = []

    var beginCount: Int { lock.withLock { _beginCount } }
    var endCount: Int { lock.withLock { _endCount } }
    var isActive: Bool { lock.withLock { _isActive } }
    var lastName: String? { lock.withLock { _lastName } }
    var deferCompletions: Bool {
        get { lock.withLock { _deferCompletions } }
        set { lock.withLock { _deferCompletions = newValue } }
    }
    var shouldGrant: Bool {
        get { lock.withLock { _shouldGrant } }
        set { lock.withLock { _shouldGrant = newValue } }
    }
    var pendingCompletionCount: Int { lock.withLock { _pendingCompletions.count } }

    func begin(
        name: String,
        expirationHandler: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        let immediateGrant: Bool? = lock.withLock {
            _beginCount += 1
            _lastName = name
            _expirationHandler = expirationHandler
            if _deferCompletions {
                _pendingCompletions.append(completion)
                return nil
            }
            let granted = _isActive || _shouldGrant
            _isActive = granted
            return granted
        }
        if let immediateGrant {
            completion(immediateGrant)
        }
    }

    func completeNextBegin(granted: Bool? = nil) {
        let next: (@Sendable (Bool) -> Void, Bool)? = lock.withLock {
            guard !_pendingCompletions.isEmpty else { return nil }
            let completion = _pendingCompletions.removeFirst()
            let didGrant = granted ?? (_isActive || _shouldGrant)
            if didGrant {
                _isActive = true
            }
            return (completion, didGrant)
        }
        if let (completion, didGrant) = next {
            completion(didGrant)
        }
    }

    func end() {
        lock.withLock {
            if _isActive {
                _isActive = false
                _endCount += 1
            }
        }
    }

    func simulateExpiration() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            _isActive = false
            _endCount += 1
            return _expirationHandler
        }
        handler?()
    }
}

private final class FakeAudioSessionController: AudioSessionControlling {
    var recordPermissionDenied = false
    var isInputAvailable = true
    var makeInputAvailableOnActivate = false
    var inputAvailableAfterRechecks: Int?
    private var inputCheckCounter = 0

    var isSystemInputMuted = false
    var currentSampleRate: Double = 48_000
    var isOtherAudioPlaying = false
    var currentInputDescription = "Built-in Microphone"
    var preferredInputSuppressedCount = 0

    var configureError: Error?
    var configureDelaySeconds: Double = 0
    var configureGate: (entered: DispatchSemaphore, release: DispatchSemaphore)?
    var configureCount = 0
    var activateCount = 0
    var deactivateCount = 0
    var onDeactivate: (() -> Void)?
    var applyPreferredInputCount = 0
    var resetCount = 0
    var nextCategoryGuardOutcome: CategoryGuardOutcome = .unchanged

    var currentCategory = "playAndRecord"
    var currentMode = "default"
    var currentOptions = ["mixWithOthers", "defaultToSpeaker", "allowBluetoothA2DP"]
    var currentInputPort = "iPad Microphone (builtInMic)"
    var currentOutputPort = "Speaker (builtInSpeaker)"
    var currentIOBufferDurationSeconds: Double = 512.0 / 48_000.0
    var currentInputLatencySeconds: Double = 0.004
    var currentChannelCount = 1

    var computedIsInputAvailable: Bool {
        if let needed = inputAvailableAfterRechecks {
            inputCheckCounter += 1
            if inputCheckCounter >= needed {
                isInputAvailable = true
                inputAvailableAfterRechecks = nil
            }
        }
        return isInputAvailable
    }

    func configure(
        settings: CaptureSettings,
        activate: Bool,
        now: Double
    ) throws -> (voiceProcessingActive: Bool, sampleRate: Double) {
        configureCount += 1
        if activate {
            activateCount += 1
        }
        if let gate = configureGate {
            gate.entered.signal()
            _ = gate.release.wait(timeout: .now() + 30.0)
        } else if configureDelaySeconds > 0 {
            Thread.sleep(forTimeInterval: configureDelaySeconds)
        }
        if let configureError {
            throw configureError
        }
        if activate && makeInputAvailableOnActivate {
            isInputAvailable = true
        }
        let vpActive = settings.voiceProcessing.isEnabled
        currentMode = vpActive ? "voiceChat" : "default"
        return (vpActive, currentSampleRate)
    }

    @discardableResult
    func applyPreferredInput(
        settings: CaptureSettings,
        voiceProcessingActive: Bool,
        isTopologyChange: Bool,
        now: Double
    ) -> Bool {
        applyPreferredInputCount += 1
        return false
    }

    func guardCategory(
        settings: CaptureSettings,
        voiceProcessingActive: Bool,
        now: Double
    ) -> CategoryGuardOutcome {
        let outcome = nextCategoryGuardOutcome
        nextCategoryGuardOutcome = .unchanged
        return outcome
    }

    func snapshot(trigger: String) -> AudioSessionSnapshot {
        AudioSessionSnapshot(
            trigger: trigger,
            category: currentCategory,
            mode: currentMode,
            options: currentOptions,
            inputPort: currentInputPort,
            outputPort: currentOutputPort,
            sampleRate: currentSampleRate,
            ioBufferDurationSeconds: currentIOBufferDurationSeconds,
            channelCount: currentChannelCount
        )
    }

    func deactivate() {
        deactivateCount += 1
        onDeactivate?()
    }

    func resetAfterMediaServicesReset() {
        resetCount += 1
    }
}

private extension FakeAudioSessionController {
    var _protocolIsInputAvailable: Bool { computedIsInputAvailable }
}

// Wrap FakeAudioSessionController so `isInputAvailable` calls `computedIsInputAvailable` cleanly.
private final class MockSessionAdapter: AudioSessionControlling {
    let inner: FakeAudioSessionController
    init(_ inner: FakeAudioSessionController) { self.inner = inner }
    var recordPermissionDenied: Bool { inner.recordPermissionDenied }
    var isInputAvailable: Bool { inner.computedIsInputAvailable }
    var isSystemInputMuted: Bool { inner.isSystemInputMuted }
    var currentSampleRate: Double { inner.currentSampleRate }
    var currentIOBufferDurationSeconds: Double { inner.currentIOBufferDurationSeconds }
    var currentInputLatencySeconds: Double { inner.currentInputLatencySeconds }
    var isOtherAudioPlaying: Bool { inner.isOtherAudioPlaying }
    var currentInputDescription: String { inner.currentInputDescription }
    var preferredInputSuppressedCount: Int { inner.preferredInputSuppressedCount }
    func configure(settings: CaptureSettings, activate: Bool, now: Double) throws -> (voiceProcessingActive: Bool, sampleRate: Double) {
        try inner.configure(settings: settings, activate: activate, now: now)
    }
    func applyPreferredInput(settings: CaptureSettings, voiceProcessingActive: Bool, isTopologyChange: Bool, now: Double) -> Bool {
        inner.applyPreferredInput(settings: settings, voiceProcessingActive: voiceProcessingActive, isTopologyChange: isTopologyChange, now: now)
    }
    func guardCategory(settings: CaptureSettings, voiceProcessingActive: Bool, now: Double) -> CategoryGuardOutcome {
        inner.guardCategory(settings: settings, voiceProcessingActive: voiceProcessingActive, now: now)
    }
    func snapshot(trigger: String) -> AudioSessionSnapshot { inner.snapshot(trigger: trigger) }
    func deactivate() { inner.deactivate() }
    func resetAfterMediaServicesReset() { inner.resetAfterMediaServicesReset() }
}

private final class FakeAudioUnitRunner: AudioUnitRunning {
    private let lock = NSLock()
    private var _isActive = false
    private var _lastDiagnostics: AudioUnitDiagnostics?
    private var _startCount = 0
    private var _stopCount = 0
    private var _abandonCount = 0
    private var _startError: Error?
    private var _queuedStartErrors: [Error] = []

    var isActive: Bool {
        get { lock.withLock { _isActive } }
        set { lock.withLock { _isActive = newValue } }
    }
    var lastDiagnostics: AudioUnitDiagnostics? {
        get { lock.withLock { _lastDiagnostics } }
        set { lock.withLock { _lastDiagnostics = newValue } }
    }
    var onMaxFramesPerSliceChanged: (@Sendable (UInt32) -> Void)?
    var startCount: Int {
        get { lock.withLock { _startCount } }
        set { lock.withLock { _startCount = newValue } }
    }
    var stopCount: Int {
        get { lock.withLock { _stopCount } }
        set { lock.withLock { _stopCount = newValue } }
    }
    var abandonCount: Int {
        get { lock.withLock { _abandonCount } }
        set { lock.withLock { _abandonCount = newValue } }
    }
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onAbandon: (() -> Void)?
    var startError: Error? {
        get { lock.withLock { _startError } }
        set { lock.withLock { _startError = newValue } }
    }
    var queuedStartErrors: [Error] {
        get { lock.withLock { _queuedStartErrors } }
        set { lock.withLock { _queuedStartErrors = newValue } }
    }
    var simulateSilentOutputConfigured = true
    var negotiatedMaxFramesPerSlice: UInt32 = 4096
    var simulatedUnitLatencySeconds: Double = 0.0
    var simulatedOnDevice: Bool = true

    private func isPostWillStartFailure(_ error: Error) -> Bool {
        if case AudioUnitRunnerError.stoppedImmediatelyAfterStart = error {
            return true
        }
        if case AudioUnitRunnerError.osStatus(let step, _) = error, step == "start" {
            return true
        }
        return false
    }

    func start(
        useVoiceProcessing: Bool,
        sampleRate: Double,
        rtState: MicRTStateRef,
        onWillStart: (_ format: PCMFormat, _ unitLatencySeconds: Double, _ onDevice: Bool) -> Bool,
        onWillStopBeforeCleanup: () -> Void
    ) throws -> AudioUnitStartOutcome {
        let pendingError: Error? = lock.withLock {
            _startCount += 1
            if !_queuedStartErrors.isEmpty {
                return _queuedStartErrors.removeFirst()
            }
            return _startError
        }
        if let pendingError, !isPostWillStartFailure(pendingError) {
            throw pendingError
        }

        let unitFormat = PCMFormat(sampleRate: sampleRate, channels: 1)
        _ = mic_rt_set_format(rtState, sampleRate, 1)

        let shouldProceed = onWillStart(unitFormat, simulatedUnitLatencySeconds, simulatedOnDevice)
        guard shouldProceed else {
            onWillStopBeforeCleanup()
            mic_rt_detach_unit(rtState)
            return .cancelledBeforeStart
        }

        onStart?()
        if let pendingError {
            onWillStopBeforeCleanup()
            mic_rt_detach_unit(rtState)
            throw pendingError
        }

        let silentConfigured = useVoiceProcessing ? simulateSilentOutputConfigured : false
        let diag = AudioUnitDiagnostics(
            useVoiceProcessing: useVoiceProcessing,
            outputBusEnabled: silentConfigured,
            silentOutputConfigured: silentConfigured,
            silentOutputCallbackCount: mic_rt_snapshot(rtState).silentOutputCallbackCount,
            requestedMaxFramesPerSlice: AudioUnitRunner.maxFramesPerSlice,
            maxFramesPerSliceSetStatus: 0,
            effectiveMaxFramesPerSlice: negotiatedMaxFramesPerSlice,
            bypassVoiceProcessingReadback: useVoiceProcessing ? 0 : nil,
            muteUplinkSetStatus: useVoiceProcessing ? 0 : nil,
            muteUplinkReadback: useVoiceProcessing ? 0 : nil,
            duckingSetStatus: useVoiceProcessing ? 0 : nil,
            duckingAdvancedEnabledReadback: useVoiceProcessing ? false : nil,
            duckingLevelReadback: useVoiceProcessing ? "min" : nil
        )
        lock.withLock {
            _isActive = true
            _lastDiagnostics = diag
        }
        return .started(
            AudioUnitStartResult(
                format: unitFormat,
                diagnostics: diag
            )
        )
    }

    func stop(rtState: MicRTStateRef) {
        lock.withLock {
            _stopCount += 1
        }
        onStop?()
        lock.withLock {
            _isActive = false
        }
        mic_rt_detach_unit(rtState)
    }

    func abandon(rtState: MicRTStateRef) {
        lock.withLock {
            _abandonCount += 1
        }
        onAbandon?()
        lock.withLock {
            _isActive = false
        }
        mic_rt_detach_unit(rtState)
    }
}

final class MicrophoneCaptureLifecycleTests: XCTestCase {
    private func makeOSStatusError(_ code: Int) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: code)
    }

    // MARK: - Lifecycle Regression Tests

    // Twenty minutes of good callbacks followed by ten minutes without another callback.
    func testTwentyMinutesGoodCallbacksFollowedByTenMinuteOutage() throws {
        let clock = TestMonotonicClock(startNs: 100_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs },
            initialAppActive: true,
            installSystemObservers: false
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .off))
        // Advance 25 ms before first callback (startup latency).
        clock.advance(seconds: 0.025)
        var live = [Int16](repeating: 400, count: 512)
        let stepNs: UInt64 = 10_666_667 // 512 frames @ 48 kHz

        // Feed 20 minutes (1,200 s) of healthy callbacks (112,500 callbacks of 512 frames).
        for i in 0..<112_500 {
            capture.injectCallbackForTesting(samples: &live, hostTime: UInt64(i + 1), nowNs: clock.nowNs)
            if i < 112_499 {
                clock.advance(ns: stepNs)
            }
        }
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        let healthySnap = capture.metricsSnapshot()
        XCTAssertEqual(healthySnap.callbackCount, 112_500)
        XCTAssertEqual(healthySnap.gapsOverOneSecond, 0)
        XCTAssertLessThan(healthySnap.longestGapSeconds, 0.02)
        XCTAssertEqual(healthySnap.renderedAudioSeconds, 1200.0, accuracy: 0.05)
        XCTAssertEqual(healthySnap.startupLatencySeconds ?? -1, 0.025, accuracy: 0.001)

        // Now capture permanently stops delivering callbacks for 10 minutes (600 s).
        clock.advance(seconds: 600.0)
        let stalledSnap = capture.metricsSnapshot()
        XCTAssertEqual(stalledSnap.longestGapSeconds, 600.0, accuracy: 0.01)
        XCTAssertEqual(stalledSnap.gapsOverOneSecond, 1)
        XCTAssertEqual(stalledSnap.timeSinceLastCallbackSeconds ?? -1, 600.0, accuracy: 0.01)

        // If a callback finally arrives 5s later (605s outage), it must NOT be double-counted!
        clock.advance(seconds: 5.0)
        capture.injectCallbackForTesting(samples: &live, hostTime: 999_999, nowNs: clock.nowNs)
        let recoveredSnap = capture.metricsSnapshot()
        XCTAssertEqual(recoveredSnap.longestGapSeconds, 605.0, accuracy: 0.01)
        XCTAssertEqual(recoveredSnap.gapsOverOneSecond, 1, "Recovery after already-reported stall must not double-count")

        // Now simulate another permanent stall and Stop during the stall.
        clock.advance(seconds: 120.0)
        capture.stop()
        // Advance clock after Stop; finalized snapshot must stay frozen at Stop time (120s, not 180s!).
        clock.advance(seconds: 60.0)
        let finalSnap = capture.metricsSnapshot()
        XCTAssertEqual(finalSnap.longestGapSeconds, 605.0, accuracy: 0.01)
        XCTAssertEqual(finalSnap.gapsOverOneSecond, 2)
        XCTAssertEqual(finalSnap.timeSinceLastCallbackSeconds ?? -1, 120.0, accuracy: 0.01)
    }

    // Session with zero successful callbacks.
    func testSessionWithZeroSuccessfulCallbacksReportsZeroAndNilLatency() throws {
        let clock = TestMonotonicClock(startNs: 50_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs }
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings())
        clock.advance(seconds: 10.0)
        capture.stop()

        let snap = capture.metricsSnapshot()
        XCTAssertEqual(snap.callbackCount, 0)
        XCTAssertNil(snap.firstCallbackNs)
        XCTAssertNil(snap.lastCallbackNs)
        XCTAssertNil(snap.startupLatencySeconds)
        XCTAssertNil(snap.timeSinceLastCallbackSeconds)
        XCTAssertEqual(snap.renderedAudioSeconds, 0)
    }

    // First launch with no recording route until activation.
    func testFirstLaunchWithNoRecordingRouteUntilActivation() throws {
        let session = FakeAudioSessionController()
        session.isInputAvailable = false
        session.makeInputAvailableOnActivate = true
        let runner = FakeAudioUnitRunner()

        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            inputRecheckCount: 2,
            inputRecheckDelaySeconds: 0.01
        )

        // Must configure and activate BEFORE checking input availability, so Start succeeds!
        XCTAssertNoThrow(try capture.start(CaptureSettings()))
        XCTAssertEqual(session.activateCount, 1)
        XCTAssertEqual(runner.startCount, 1)
        XCTAssertEqual(capture.state, .starting)

        var live = [Int16](repeating: 300, count: 512)
        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        capture.stop()

        // Also test when route settles on bounded recheck shortly after activation.
        let settlingSession = FakeAudioSessionController()
        settlingSession.isInputAvailable = false
        settlingSession.inputAvailableAfterRechecks = 2
        let runner2 = FakeAudioUnitRunner()
        let capture2 = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(settlingSession) },
            runnerFactory: { runner2 },
            inputRecheckCount: 3,
            inputRecheckDelaySeconds: 0.01
        )
        XCTAssertNoThrow(try capture2.start(CaptureSettings()))
        XCTAssertEqual(runner2.startCount, 1)
        capture2.stop()
    }

    // Background refusal followed by interruption-ended and route-change notifications.
    func testBackgroundRefusalLatchesThroughInterruptionEndedAndRouteChanges() throws {
        let clock = TestMonotonicClock(startNs: 20_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let bgTasks = FakeBackgroundTaskController()

        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            backgroundTaskController: bgTasks,
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(silentStartTimeoutSeconds: 0.5),
            initialAppActive: true,
            installSystemObservers: false,
            missingInputDebounceSeconds: 0
        )
        capture.setDebugManualTimersForTesting(true)

        let notifyExp = expectation(description: "onNeedsForeground delivered")
        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private var _snapshots: [AudioSessionSnapshot] = []
            private var _interruptions: [InterruptionEvent] = []
            func addSnapshot(_ s: AudioSessionSnapshot) { lock.withLock { _snapshots.append(s) } }
            func addInterruption(_ e: InterruptionEvent) { lock.withLock { _interruptions.append(e) } }
            var snapshots: [AudioSessionSnapshot] { lock.withLock { _snapshots } }
            var interruptions: [InterruptionEvent] { lock.withLock { _interruptions } }
        }
        let collector = Collector()
        capture.onSessionSnapshot = { collector.addSnapshot($0) }
        capture.onInterruption = { collector.addInterruption($0) }
        capture.onNeedsForeground = { completion in
            // Background task must still be active when notification delivery begins!
            XCTAssertTrue(bgTasks.isActive)
            completion()
            notifyExp.fulfill()
        }

        try capture.start(CaptureSettings())
        var live = [Int16](repeating: 400, count: 512)
        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Background + interruption + refusal.
        capture.handleAppActiveChangedEvent(false)
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .interrupted("Another app or call"))

        session.configureError = makeOSStatusError(AVAudioSession.ErrorCode.cannotStartRecording.rawValue)
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()

        wait(for: [notifyExp], timeout: 15.0)
        XCTAssertEqual(capture.state, .needsForeground)
        XCTAssertTrue(capture.isBackgroundRefusalLatched)
        XCTAssertEqual(capture.restartCount, 0)
        XCTAssertEqual(capture.scheduledRetryCount, 0)

        let activatesAtRefusal = session.activateCount
        let startsAtRefusal = runner.startCount

        // While still backgrounded, send another interruption-ended AND route changes (including missing input!).
        session.configureError = nil
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        session.isInputAvailable = false
        capture.handleRouteChangeEvent(reason: .oldDeviceUnavailable)
        session.isInputAvailable = true
        capture.handleRouteChangeEvent(reason: .newDeviceAvailable)
        capture.flushQueueForTesting()

        // Latch MUST hold: no activation, no start, state remains `.needsForeground`, NOT `.noInputAvailable`!
        XCTAssertEqual(capture.state, .needsForeground)
        XCTAssertTrue(capture.isBackgroundRefusalLatched)
        XCTAssertEqual(session.activateCount, activatesAtRefusal)
        XCTAssertEqual(runner.startCount, startsAtRefusal)

        // Diagnostics were still recorded while latched.
        let diagExp = expectation(description: "MainActor diagnostic callbacks drained")
        DispatchQueue.main.async { diagExp.fulfill() }
        wait(for: [diagExp], timeout: 15.0)
        XCTAssertTrue(collector.snapshots.contains(where: { $0.trigger.contains("Route change") }))
        XCTAssertGreaterThanOrEqual(collector.interruptions.count, 3)

        // Foregrounding clears latch and resumes automatically!
        capture.handleAppActiveChangedEvent(true)
        capture.flushQueueForTesting()
        XCTAssertFalse(capture.isBackgroundRefusalLatched)
        XCTAssertEqual(capture.state, .recovering)
        XCTAssertEqual(runner.startCount, startsAtRefusal + 1)

        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        capture.stop()
    }

    // Temporary input loss followed by a non-topology route notification.
    func testTemporaryInputLossDebouncedAndRecoversOnNonTopologyRouteChangeAndForeground() throws {
        let clock = TestMonotonicClock(startNs: 30_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs },
            missingInputDebounceSeconds: 0.08,
            missingInputRetryDelays: [0.5, 1.0]
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings())
        var live = [Int16](repeating: 300, count: 512)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Part A: Transient missing-input glitch that recovers before debounce window -> stays `.running`!
        session.isInputAvailable = false
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .running, "Transient input loss must be debounced before stopping")
        XCTAssertTrue(capture.hasPendingMissingInputDebounceForTesting)
        XCTAssertTrue(runner.isActive)

        session.isInputAvailable = true
        capture.handleRouteChangeEvent(reason: .override)
        capture.flushQueueForTesting()
        XCTAssertFalse(capture.hasPendingMissingInputDebounceForTesting, "Restoring input must cancel debounce timer")
        XCTAssertFalse(capture.fireMissingInputDebounceForTesting())
        XCTAssertEqual(capture.state, .running)
        XCTAssertEqual(runner.startCount, 1)

        // Part B: Persistent missing-input past debounce -> enters `.noInputAvailable`,
        // then recovers on a NON-TOPOLOGY route notification (`.routeConfigurationChange`)!
        session.isInputAvailable = false
        capture.handleRouteChangeEvent(reason: .categoryChange)
        capture.flushQueueForTesting()
        XCTAssertTrue(capture.fireMissingInputDebounceForTesting())
        XCTAssertEqual(capture.state, .noInputAvailable)
        XCTAssertFalse(runner.isActive)

        session.isInputAvailable = true
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .recovering)
        XCTAssertEqual(runner.startCount, 2)

        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Part C: `.noInputAvailable` also recovers on foreground activation even with no route notification!
        session.isInputAvailable = false
        capture.handleRouteChangeEvent(reason: .override)
        capture.flushQueueForTesting()
        XCTAssertTrue(capture.fireMissingInputDebounceForTesting())
        XCTAssertEqual(capture.state, .noInputAvailable)

        session.isInputAvailable = true
        capture.handleAppActiveChangedEvent(true)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .recovering)
        XCTAssertEqual(runner.startCount, 3)

        capture.stop()
    }

    // Two short zero runs separated by an interruption.
    func testTwoShortZeroRunsSeparatedByInterruptionDoNotTriggerSilentFault() throws {
        let clock = TestMonotonicClock(startNs: 10_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs }
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings())
        var live = [Int16](repeating: 300, count: 480)
        var zeros = [Int16](repeating: 0, count: 480) // 10 ms @ 48 kHz

        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // 600 ms of exact-zero unmuted audio before interruption.
        for _ in 0..<60 {
            clock.advance(seconds: 0.010)
            capture.injectCallbackForTesting(samples: &zeros, nowNs: clock.nowNs)
        }

        // Interruption begins (stops & detaches unit) and ends 0.5 s later.
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        clock.advance(seconds: 0.5)
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()

        // Another 600 ms of exact-zero unmuted audio after interruption.
        for _ in 0..<60 {
            clock.advance(seconds: 0.010)
            capture.injectCallbackForTesting(samples: &zeros, nowNs: clock.nowNs)
        }

        let snap = capture.metricsSnapshot()
        XCTAssertEqual(snap.silentInput.totalExactZeroSeconds, 1.2, accuracy: 0.02)
        XCTAssertEqual(snap.silentInput.longestExactZeroRunSeconds, 0.6, accuracy: 0.02)
        XCTAssertEqual(snap.silentInput.runsOverOneSecond, 0)
        XCTAssertFalse(snap.silentInput.hasFault)
        capture.stop()
    }

    // Render errors without a one-second callback gap.
    func testRenderErrorsRecordedWithoutOneSecondGapAndOversizedBufferResizes() throws {
        let clock = TestMonotonicClock(startNs: 20_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs }
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings())
        var live = [Int16](repeating: 400, count: 512)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Two render errors separated by normal 10.67 ms callbacks -> NO 1s gap, yet errors are captured!
        clock.advance(seconds: 0.010)
        capture.injectRenderErrorForTesting(status: -10863, nowNs: clock.nowNs)
        clock.advance(seconds: 0.010)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        clock.advance(seconds: 0.010)
        capture.injectRenderErrorForTesting(status: -10851, nowNs: clock.nowNs)
        clock.advance(seconds: 0.010)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)

        let snap = capture.metricsSnapshot()
        XCTAssertEqual(snap.gapsOverOneSecond, 0)
        XCTAssertLessThan(snap.longestGapSeconds, 0.1)
        XCTAssertEqual(snap.renderErrorCount, 2)
        XCTAssertEqual(snap.lastRenderError, -10851)
        XCTAssertNotNil(snap.lastRenderErrorNs)

        // Oversized slice triggers off-audio-thread buffer resize and restart!
        let oversizedFrames = AudioUnitRunner.maxFramesPerSlice + 2048
        clock.advance(seconds: 0.010)
        capture.injectRenderErrorForTesting(status: kAudioUnitErr_TooManyFramesToProcess, rejectedFrames: oversizedFrames, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()

        let resizedSnap = capture.metricsSnapshot()
        XCTAssertEqual(resizedSnap.oversizedBufferCount, 1)
        XCTAssertEqual(resizedSnap.lastRejectedFrameCount, oversizedFrames)
        XCTAssertGreaterThanOrEqual(resizedSnap.bufferCapacityFrames, oversizedFrames)
        XCTAssertEqual(runner.startCount, 2)

        capture.stop()
    }

    // Five automatic route rebuilds within ten seconds.
    func testFiveAutomaticRouteRebuildsWithinTenSecondsEnforcesRollingBudget() throws {
        let clock = TestMonotonicClock(startNs: 30_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs }
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings())
        var live = [Int16](repeating: 400, count: 512)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        XCTAssertEqual(capture.restartCount, 0)

        // Perform 5 automatic sample-rate route rebuilds within 10 seconds -> all 5 succeed.
        for i in 1...5 {
            clock.advance(seconds: 1.0)
            session.currentSampleRate = (i % 2 == 1) ? 44_100 : 48_000
            capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
            capture.flushQueueForTesting()
            XCTAssertEqual(capture.state, .recovering, "Rebuild \(i) must transition through .recovering")

            clock.advance(seconds: 0.01)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()
            XCTAssertEqual(capture.state, .running, "Rebuild \(i) must recover to .running on fresh callback")
        }
        XCTAssertEqual(capture.restartCount, 5)
        XCTAssertEqual(capture.successfulRecoveryCount, 5)

        // 6th automatic route rebuild within the same 10-second window MUST exhaust the rolling budget!
        clock.advance(seconds: 1.0)
        session.currentSampleRate = 48_000
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()

        if case .hardwareFailure = capture.state {
            // Expected in foreground.
        } else {
            XCTFail("6th automatic route rebuild within 10s must exhaust budget into .hardwareFailure, got \(capture.state)")
        }
        XCTAssertFalse(capture.isSessionWanted)
    }

    // MARK: - Additional Regression Tests

    // Stall transitions immediately to `.recovering`, clears level,
    // begins background task before stopping unit, and rejects stale callbacks.
    func testStallTransitionsToRecoveringClearsLevelBeginsBackgroundTaskAndRequiresFreshCallback() throws {
        let clock = TestMonotonicClock(startNs: 40_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let bgTasks = FakeBackgroundTaskController()

        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            backgroundTaskController: bgTasks,
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(initialDelaySeconds: 0.5, silentStartTimeoutSeconds: 0.5)
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings())
        var loud = [Int16](repeating: 10_000, count: 512)
        capture.injectCallbackForTesting(samples: &loud, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        XCTAssertGreaterThan(capture.levelDBFS, -20.0)

        // Stall > 1 second without callbacks.
        clock.advance(seconds: 1.2)
        capture.runWatchdogTickForTesting()

        // Must immediately leave `.running`, clear level, begin background task, and stop unit!
        XCTAssertEqual(capture.state, .recovering)
        XCTAssertFalse(runner.isActive)
        XCTAssertLessThanOrEqual(capture.levelDBFS, -100.0)
        XCTAssertTrue(bgTasks.isActive)
        XCTAssertGreaterThanOrEqual(bgTasks.beginCount, 1)

        // Returning to foreground immediately evaluates overdue recovery without waiting for backoff.
        capture.handleAppActiveChangedEvent(true)
        capture.flushQueueForTesting()
        XCTAssertTrue(runner.isActive)

        // Inject a callback and then stall 1.5s BEFORE watchdog runs -> must NOT promote stale callback to `.running`!
        let callbackTs = clock.nowNs
        capture.injectCallbackForTesting(samples: &loud, nowNs: callbackTs)
        clock.advance(seconds: 1.5)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .recovering, "Stale callback (>1s old) must not promote unit to .running")

        capture.stop()
        XCTAssertFalse(bgTasks.isActive)
    }

    // Releasing the last reference to MicrophoneCapture on its own capture queue must not deadlock.
    func testDeinitOnCaptureQueueDoesNotDeadlock() {
        let exp = expectation(description: "Deinit completed on capture queue without deadlock")
        var capture: MicrophoneCapture? = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(FakeAudioSessionController()) },
            runnerFactory: { FakeAudioUnitRunner() }
        )

        let strongRef = capture!
        capture = nil
        strongRef.enqueueOnCaptureQueueForTesting {
            // `strongRef` is captured by this closure on the capture queue and released when it exits!
            _ = strongRef.state
            DispatchQueue.main.async {
                exp.fulfill()
            }
        }

        wait(for: [exp], timeout: 15.0)
    }

    // Category guard distinguishes repaired, failed, and suppressed outcomes.
    func testCategoryGuardTracksDriftRepairsFailuresAndSuppressionsSeparately() throws {
        let clock = TestMonotonicClock(startNs: 45_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs }
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings())
        var live = [Int16](repeating: 300, count: 512)
        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()

        session.nextCategoryGuardOutcome = .repaired
        capture.handleRouteChangeEvent(reason: .categoryChange)
        capture.flushQueueForTesting()

        session.nextCategoryGuardOutcome = .failed("OSStatus -50")
        capture.handleRouteChangeEvent(reason: .categoryChange)
        capture.flushQueueForTesting()

        session.nextCategoryGuardOutcome = .suppressed("Rate limit reached")
        capture.handleRouteChangeEvent(reason: .categoryChange)
        capture.flushQueueForTesting()

        XCTAssertEqual(capture.categoryGuardCount, 3)
        XCTAssertEqual(capture.categoryRepairSuccessCount, 1)
        XCTAssertEqual(capture.categoryRepairFailureCount, 1)
        XCTAssertEqual(capture.categoryRepairSuppressedCount, 1)
        XCTAssertEqual(capture.lastCategoryRepairError, "Rate limit reached")
        capture.stop()
    }

    // MARK: - Core Lifecycle Verification Tests

    // Media services reset discards & rebuilds all audio objects and waits in `.needsUserStart`.
    func testMediaServicesResetRebuildsObjectsAndWaitsForExplicitStart() throws {
        let clock = TestMonotonicClock(startNs: 46_000_000_000)
        var sessions: [FakeAudioSessionController] = []
        var runners: [FakeAudioUnitRunner] = []

        let capture = MicrophoneCapture(
            sessionFactory: {
                let s = FakeAudioSessionController()
                sessions.append(s)
                return MockSessionAdapter(s)
            },
            runnerFactory: {
                let r = FakeAudioUnitRunner()
                runners.append(r)
                return r
            },
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(silentStartTimeoutSeconds: 0.3),
            initialAppActive: true,
            installSystemObservers: false
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .off))
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(runners.count, 1)
        XCTAssertEqual(capture.state, .starting)

        var live = [Int16](repeating: 300, count: 512)
        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Trigger media services reset.
        capture.handleMediaServicesResetEvent()
        capture.flushQueueForTesting()

        XCTAssertEqual(runners.count, 2)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(runners[0].abandonCount, 1)
        XCTAssertEqual(sessions[0].resetCount, 1)
        XCTAssertEqual(runners[1].startCount, 0)
        XCTAssertEqual(sessions[1].activateCount, 0)
        XCTAssertEqual(capture.state, .needsUserStart)
        XCTAssertEqual(capture.mediaResetCount, 1)
        XCTAssertFalse(capture.isSessionWanted)

        // App becoming active MUST NOT auto-restart after media services reset.
        capture.handleAppActiveChangedEvent(false)
        capture.handleAppActiveChangedEvent(true)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .needsUserStart)
        XCTAssertEqual(runners[1].startCount, 0)

        // Explicit user Start uses the rebuilt objects and starts cleanly.
        try capture.start(CaptureSettings(voiceProcessing: .off))
        XCTAssertEqual(runners[1].startCount, 1)
        XCTAssertEqual(sessions[1].activateCount, 1)
        XCTAssertEqual(capture.state, .starting)

        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        capture.stop()
    }

    // Treat `shouldResume` as a hint and judge resume by whether real audio callbacks arrive.
    func testShouldResumeIsHintAndResumeRequiresRealCallbacks() throws {
        let clock = TestMonotonicClock(startNs: 47_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()

        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(
                initialDelaySeconds: 0.05,
                silentStartTimeoutSeconds: 0.15,
                maxConsecutiveSilentStarts: 2
            ),
            initialAppActive: true,
            installSystemObservers: false
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .off))
        var live = [Int16](repeating: 500, count: 512)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .interrupted("Another app or call"))

        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: false)
        capture.flushQueueForTesting()

        XCTAssertEqual(capture.state, .recovering)
        XCTAssertEqual(runner.startCount, 2)

        // Fire 1 silent-start timeout with NO callbacks -> must schedule retry rather than claim `.running`.
        clock.advance(seconds: 0.20)
        XCTAssertTrue(capture.fireSilentStartForTesting())
        XCTAssertGreaterThanOrEqual(capture.scheduledRetryCount, 1)
        XCTAssertNotEqual(capture.state, .running)

        // Fire the scheduled retry so the replacement unit starts, then deliver a real callback -> `.running`!
        clock.advance(seconds: 0.05)
        XCTAssertTrue(capture.firePendingRestartForTesting())
        XCTAssertEqual(capture.state, .recovering)
        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        capture.stop()
    }

    // Stop cancels every pending retry, timer, and in-flight activation,
    // and cancelled retries are NOT counted as actual restarts.
    func testStopCancelsPendingRetryTimerAndInFlightActivationWithoutCountingCancelledRestart() throws {
        let clock = TestMonotonicClock(startNs: 48_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()

        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(
                initialDelaySeconds: 0.25,
                silentStartTimeoutSeconds: 0.5
            ),
            initialAppActive: true,
            installSystemObservers: false
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .off))
        var live = [Int16](repeating: 250, count: 512)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Force a failure on resume so a retry work item is scheduled.
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        session.configureError = AudioUnitRunnerError.osStatus(step: "start", status: -10851)
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.scheduledRetryCount, 1)
        XCTAssertTrue(capture.hasPendingRestartForTesting)
        XCTAssertEqual(capture.restartCount, 0, "Scheduled retry that has not started a unit must not count as actual restart")

        // Stop before the retry fires -> retry is cancelled and never runs.
        let startsBeforeStop = runner.startCount
        let activatesBeforeStop = session.activateCount
        capture.stop()
        XCTAssertEqual(capture.state, .off)
        XCTAssertFalse(capture.isSessionWanted)
        XCTAssertEqual(capture.cancelledRetryCount, 1)
        XCTAssertEqual(capture.restartCount, 0)
        XCTAssertFalse(capture.hasPendingRestartForTesting)
        XCTAssertFalse(capture.firePendingRestartForTesting(), "Cancelled retry work item must not execute after stop()")
        XCTAssertEqual(capture.state, .off)
        XCTAssertEqual(runner.startCount, startsBeforeStop)
        XCTAssertEqual(session.activateCount, activatesBeforeStop)

        // Verify Stop cancels an in-flight activation deterministically via a semaphore gate.
        session.configureError = nil
        try capture.start(CaptureSettings(voiceProcessing: .off))
        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()

        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()

        let configureEntered = DispatchSemaphore(value: 0)
        let configureRelease = DispatchSemaphore(value: 0)
        session.configureGate = (entered: configureEntered, release: configureRelease)
        defer {
            session.configureGate = nil
            configureRelease.signal()
        }

        let startsBeforeInFlight = runner.startCount
        let cancelEpochBeforeStop = capture.debugCancelEpoch
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        XCTAssertEqual(
            configureEntered.wait(timeout: .now() + 15.0),
            .success,
            "In-flight activation must enter session.configure before stop() races it"
        )

        let stopDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            capture.stop()
            stopDone.signal()
        }

        let epochDeadline = Date().addingTimeInterval(15.0)
        while capture.debugCancelEpoch == cancelEpochBeforeStop && Date() < epochDeadline {
            usleep(1_000)
        }
        XCTAssertGreaterThan(capture.debugCancelEpoch, cancelEpochBeforeStop, "stop() must bump cancel epoch immediately while configure is in flight")

        configureRelease.signal()
        XCTAssertEqual(stopDone.wait(timeout: .now() + 15.0), .success)

        XCTAssertEqual(capture.state, .off)
        XCTAssertEqual(runner.startCount, startsBeforeInFlight, "In-flight activation cancelled by Stop must not start the AudioUnit")
        XCTAssertFalse(runner.isActive)
    }

    // Distinct states for permission denied, no input, mic covered/muted, interrupted, hardware failure.
    func testSeparateDistinctCaptureStates() throws {
        // 1. Permission denied
        do {
            let session = FakeAudioSessionController()
            session.recordPermissionDenied = true
            let capture = MicrophoneCapture(sessionFactory: { MockSessionAdapter(session) }, runnerFactory: { FakeAudioUnitRunner() })
            XCTAssertThrowsError(try capture.start(CaptureSettings()))
            XCTAssertEqual(capture.state, .permissionDenied)
        }

        // 2. No input available at start (checked AFTER activation + bounded rechecks)
        do {
            let session = FakeAudioSessionController()
            session.isInputAvailable = false
            let capture = MicrophoneCapture(
                sessionFactory: { MockSessionAdapter(session) },
                runnerFactory: { FakeAudioUnitRunner() },
                inputRecheckCount: 1,
                inputRecheckDelaySeconds: 0.005
            )
            XCTAssertThrowsError(try capture.start(CaptureSettings()))
            XCTAssertEqual(session.activateCount, 1, "Must configure/activate before declaring no input")
            XCTAssertEqual(capture.state, .noInputAvailable)
        }

        // 3. Hardware failure at start
        do {
            let session = FakeAudioSessionController()
            let runner = FakeAudioUnitRunner()
            runner.startError = AudioUnitRunnerError.osStatus(step: "initialize", status: -10868)
            let capture = MicrophoneCapture(sessionFactory: { MockSessionAdapter(session) }, runnerFactory: { runner })
            XCTAssertThrowsError(try capture.start(CaptureSettings()))
            if case .hardwareFailure(let msg) = capture.state {
                XCTAssertTrue(msg.contains("-10868"))
            } else {
                XCTFail("Expected .hardwareFailure, got \(capture.state)")
            }
        }

        // 4. Built-in mic covered / muted vs ordinary interruption vs system input mute vs no input on route change
        do {
            let clock = TestMonotonicClock(startNs: 49_000_000_000)
            let session = FakeAudioSessionController()
            let runner = FakeAudioUnitRunner()
            let capture = MicrophoneCapture(
                sessionFactory: { MockSessionAdapter(session) },
                runnerFactory: { runner },
                nowNsProvider: { clock.nowNs },
                missingInputDebounceSeconds: 0
            )
            capture.setDebugManualTimersForTesting(true)
            try capture.start(CaptureSettings())
            var live = [Int16](repeating: 400, count: 512)
            capture.injectCallbackForTesting(samples: &live)
            capture.runWatchdogTickForTesting()
            XCTAssertEqual(capture.state, .running)

            var onsetCount = 0
            var lastOnsetGen: UInt64 = 0
            var recoveredGens: [UInt64] = []
            let onsetLock = NSLock()
            capture.onInterruptionOnset = { gen in
                onsetLock.withLock {
                    onsetCount += 1
                    lastOnsetGen = gen
                }
            }
            capture.onCaptureRecovered = { gen in
                onsetLock.withLock { recoveredGens.append(gen) }
            }

            capture.handleSystemInputMuteChangedEvent(true)
            capture.flushQueueForTesting()
            if case .microphoneCoveredOrMuted = capture.state {} else {
                XCTFail("Expected .microphoneCoveredOrMuted on system input mute, got \(capture.state)")
            }
            XCTAssertGreaterThanOrEqual(onsetLock.withLock { onsetCount }, 1)
            let afterSystemMuteCount = onsetLock.withLock { onsetCount }
            let genAfterSystemMute = onsetLock.withLock { lastOnsetGen }
            capture.handleSystemInputMuteChangedEvent(false)
            capture.flushQueueForTesting()
            XCTAssertEqual(capture.state, .running)
            XCTAssertEqual(onsetLock.withLock { recoveredGens.last }, genAfterSystemMute)

            capture.handleInterruptionEvent(type: .began, reason: .builtInMicMuted)
            capture.flushQueueForTesting()
            if case .microphoneCoveredOrMuted(let reason) = capture.state {
                XCTAssertTrue(reason.localizedCaseInsensitiveContains("cover") || reason.localizedCaseInsensitiveContains("muted"))
            } else {
                XCTFail("Expected .microphoneCoveredOrMuted for builtInMicMuted, got \(capture.state)")
            }
            XCTAssertGreaterThan(onsetLock.withLock { onsetCount }, afterSystemMuteCount)
            let afterBuiltInMutedCount = onsetLock.withLock { onsetCount }

            capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
            capture.flushQueueForTesting()
            capture.injectCallbackForTesting(samples: &live)
            capture.runWatchdogTickForTesting()
            XCTAssertEqual(capture.state, .running)

            capture.handleInterruptionEvent(type: .began, reason: .default)
            capture.flushQueueForTesting()
            XCTAssertEqual(capture.state, .interrupted("Another app or call"))
            XCTAssertGreaterThan(onsetLock.withLock { onsetCount }, afterBuiltInMutedCount)

            session.isInputAvailable = false
            capture.handleRouteChangeEvent(reason: .oldDeviceUnavailable)
            capture.flushQueueForTesting()
            XCTAssertEqual(capture.state, .noInputAvailable)

            session.isInputAvailable = true
            capture.handleRouteChangeEvent(reason: .newDeviceAvailable)
            capture.flushQueueForTesting()
            XCTAssertEqual(capture.state, .recovering)
            capture.injectCallbackForTesting(samples: &live)
            capture.runWatchdogTickForTesting()
            XCTAssertEqual(capture.state, .running)

            capture.stop()
        }
    }

    // Logs actual session & route values on activation and every route change.
    func testLogsSessionSnapshotAfterActivationAndRouteChange() throws {
        let clock = TestMonotonicClock(startNs: 50_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs }
        )
        capture.setDebugManualTimersForTesting(true)

        let exp = expectation(description: "Receives activation and route change snapshots")
        exp.expectedFulfillmentCount = 2
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var _items: [AudioSessionSnapshot] = []
            func append(_ item: AudioSessionSnapshot) { lock.withLock { _items.append(item) } }
            var items: [AudioSessionSnapshot] { lock.withLock { _items } }
        }
        let box = Box()
        capture.onSessionSnapshot = { snap in
            box.append(snap)
            exp.fulfill()
        }

        try capture.start(CaptureSettings(voiceProcessing: .off))
        session.currentOutputPort = "AirPods (bluetoothA2DP)"
        session.currentIOBufferDurationSeconds = 512.0 / 48_000.0
        capture.handleRouteChangeEvent(reason: .newDeviceAvailable)

        wait(for: [exp], timeout: 15.0)
        let received = box.items
        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received[0].trigger, "Activation")
        XCTAssertEqual(received[0].category, "playAndRecord")
        XCTAssertEqual(received[0].mode, "default")
        XCTAssertEqual(received[0].channelCount, 1)
        XCTAssertEqual(received[1].trigger, "Route change (New device available)")
        XCTAssertEqual(received[1].outputPort, "AirPods (bluetoothA2DP)")
        XCTAssertEqual(received[1].ioBufferDurationMs, 10.67, accuracy: 0.05)

        capture.stop()
    }

    // Interruption polling reaching unit startup must not strand capture
    // when startup throws a busy-session error or a transient start error.
    func testInterruptionPollStartFailureRecoversWithoutFurtherNotification() throws {
        let clock = TestMonotonicClock(startNs: 55_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(initialDelaySeconds: 0.05, silentStartTimeoutSeconds: 0.5),
            initialAppActive: true,
            installSystemObservers: false,
            interruptionRetryIntervalSeconds: 0.05
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .off))
        var live = [Int16](repeating: 400, count: 512)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        XCTAssertEqual(runner.startCount, 1)

        // Queue two startup errors for interruption polling:
        // 1) busy-session error (must restore `.interrupted` so polling continues)
        // 2) transient AudioUnit start error (must route through backoff recovery)
        // Then the scheduled retry succeeds with no further system notification.
        runner.queuedStartErrors = [
            makeOSStatusError(AVAudioSession.ErrorCode.isBusy.rawValue),
            AudioUnitRunnerError.osStatus(step: "start", status: -10851),
        ]

        let genLock = NSLock()
        var lastOnsetGen: UInt64 = 0
        var lastRecoveredGen: UInt64?
        capture.onInterruptionOnset = { gen in
            genLock.withLock { lastOnsetGen = gen }
        }
        capture.onCaptureRecovered = { gen in
            genLock.withLock { lastRecoveredGen = gen }
        }

        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .interrupted("Another app or call"))
        let initialOnsetGen = genLock.withLock { lastOnsetGen }
        XCTAssertGreaterThan(initialOnsetGen, 0)

        // Poll 1: hits busy-session error -> restores `.interrupted` and keeps interruption retry armed.
        clock.advance(seconds: 0.05)
        XCTAssertTrue(capture.fireInterruptionRetryForTesting())
        XCTAssertEqual(runner.startCount, 2)
        XCTAssertEqual(capture.state, .interrupted("Another app or call"))

        // Poll 2: hits transient AudioUnit start error -> routes through backoff recovery.
        clock.advance(seconds: 0.05)
        XCTAssertTrue(capture.fireInterruptionRetryForTesting())
        XCTAssertEqual(runner.startCount, 3)
        XCTAssertGreaterThanOrEqual(capture.scheduledRetryCount, 1)

        // Backoff retry succeeds with no further system notification.
        clock.advance(seconds: 0.05)
        XCTAssertTrue(capture.firePendingRestartForTesting())

        XCTAssertTrue(runner.isActive, "Recovery retry must succeed without any further notification")
        XCTAssertEqual(runner.startCount, 4)
        XCTAssertGreaterThanOrEqual(capture.scheduledRetryCount, 1)

        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        let latestOnsetGen = genLock.withLock { lastOnsetGen }
        XCTAssertGreaterThanOrEqual(latestOnsetGen, initialOnsetGen)
        XCTAssertEqual(
            genLock.withLock { lastRecoveredGen },
            latestOnsetGen,
            "Authoritative poll recovery without .ended must emit matching latest interruption generation"
        )
        capture.stop()
    }

    // Stopping the audio unit for stalls, interruptions,
    // missing input, and rebuilds must wait until UIKit's background-task acquisition completes.
    func testBackgroundTaskAcquiredBeforeStoppingUnitAcrossRecoveryPaths() throws {
        let clock = TestMonotonicClock(startNs: 60_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let bgTasks = FakeBackgroundTaskController()
        bgTasks.deferCompletions = true

        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            backgroundTaskController: bgTasks,
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(initialDelaySeconds: 0.5, silentStartTimeoutSeconds: 0.5),
            initialAppActive: true,
            installSystemObservers: false,
            missingInputDebounceSeconds: 0
        )
        capture.setDebugManualTimersForTesting(true)

        var live = [Int16](repeating: 500, count: 512)
        func bringToRunning() throws {
            if capture.state == .off {
                try capture.start(CaptureSettings(voiceProcessing: .off))
            }
            clock.advance(seconds: 0.01)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()
            XCTAssertEqual(capture.state, .running)
        }

        // 1. Stall path: unit must stay active until background task acquisition completes.
        try bringToRunning()
        let stopsBeforeStall = runner.stopCount
        clock.advance(seconds: 1.2)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(bgTasks.pendingCompletionCount, 1)
        XCTAssertTrue(runner.isActive, "Unit must not stop before background task acquisition completes on stall")
        XCTAssertEqual(runner.stopCount, stopsBeforeStall)
        bgTasks.completeNextBegin()
        capture.flushQueueForTesting()
        XCTAssertTrue(bgTasks.isActive)
        XCTAssertFalse(runner.isActive)
        XCTAssertEqual(runner.stopCount, stopsBeforeStall + 1)
        capture.stop()

        // 2. Interruption path: unit must stay active until background task acquisition completes.
        try bringToRunning()
        let stopsBeforeInterruption = runner.stopCount
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        XCTAssertEqual(bgTasks.pendingCompletionCount, 1)
        XCTAssertTrue(runner.isActive, "Unit must not stop before background task acquisition completes on interruption")
        XCTAssertEqual(runner.stopCount, stopsBeforeInterruption)
        bgTasks.completeNextBegin()
        capture.flushQueueForTesting()
        XCTAssertTrue(bgTasks.isActive)
        XCTAssertFalse(runner.isActive)
        XCTAssertEqual(runner.stopCount, stopsBeforeInterruption + 1)
        capture.stop()

        // 3. Missing-input path: unit must stay active until background task acquisition completes.
        try bringToRunning()
        let stopsBeforeNoInput = runner.stopCount
        session.isInputAvailable = false
        capture.handleRouteChangeEvent(reason: .oldDeviceUnavailable)
        capture.flushQueueForTesting()
        XCTAssertEqual(bgTasks.pendingCompletionCount, 1)
        XCTAssertTrue(runner.isActive, "Unit must not stop before background task acquisition completes on missing input")
        XCTAssertEqual(runner.stopCount, stopsBeforeNoInput)
        bgTasks.completeNextBegin()
        capture.flushQueueForTesting()
        XCTAssertTrue(bgTasks.isActive)
        XCTAssertFalse(runner.isActive)
        XCTAssertEqual(capture.state, .noInputAvailable)
        XCTAssertEqual(runner.stopCount, stopsBeforeNoInput + 1)
        session.isInputAvailable = true
        capture.stop()

        // 4. Rebuild path (route sample-rate change): unit must stay active until background task completes.
        try bringToRunning()
        let stopsBeforeRebuild = runner.stopCount
        let startsBeforeRebuild = runner.startCount
        session.currentSampleRate = 44_100
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()
        XCTAssertEqual(bgTasks.pendingCompletionCount, 1)
        XCTAssertTrue(runner.isActive, "Unit must not stop before background task acquisition completes on rebuild")
        XCTAssertEqual(runner.stopCount, stopsBeforeRebuild)
        bgTasks.completeNextBegin()
        capture.flushQueueForTesting()
        XCTAssertTrue(bgTasks.isActive)
        XCTAssertEqual(runner.stopCount, stopsBeforeRebuild + 1)
        XCTAssertEqual(runner.startCount, startsBeforeRebuild + 1)
        capture.stop()
    }

    // Slow unit teardown and session deactivation during Stop
    // must not manufacture a failing gap; real pre-stop gaps remain preserved.
    func testSlowStopAndDeactivationDoNotManufactureFailingGap() throws {
        let clock = TestMonotonicClock(startNs: 80_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs }
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .off))
        capture.markDidEnterBackground(at: clock.nowNs)
        var live = [Int16](repeating: 400, count: 512)
        let stepNs: UInt64 = 10_666_667
        for i in 0..<200 {
            capture.injectCallbackForTesting(samples: &live, hostTime: UInt64(i + 1), nowNs: clock.nowNs)
            if i < 199 {
                clock.advance(ns: stepNs)
            }
        }
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Advance 10ms before Stop; simulate an in-flight callback during unit stop + 0.6s stop + 1.5s deactivation.
        clock.advance(seconds: 0.010)
        runner.onStop = {
            clock.advance(seconds: 0.015)
            var trailing = [Int16](repeating: 400, count: 512)
            capture.injectCallbackForTesting(samples: &trailing, hostTime: 999, nowNs: clock.nowNs)
            clock.advance(seconds: 0.60)
        }
        session.onDeactivate = {
            clock.advance(seconds: 1.50)
        }

        capture.stop()
        let cleanSnap = capture.metricsSnapshot()
        XCTAssertEqual(cleanSnap.gapsOverOneSecond, 0, "Slow Stop teardown/deactivation must not create a failing gap")
        XCTAssertLessThan(cleanSnap.longestGapSeconds, 0.05)
        XCTAssertEqual(cleanSnap.backgroundIntervalRT?.gapsOverOneSecond, 0)
        XCTAssertLessThan(cleanSnap.backgroundIntervalRT?.longestGapSeconds ?? 99, 0.05)

        // Real pre-stop stall MUST still be measured accurately while excluding deactivation latency.
        runner.onStop = nil
        session.onDeactivate = {
            clock.advance(seconds: 3.0)
        }
        try capture.start(CaptureSettings(voiceProcessing: .off))
        capture.injectCallbackForTesting(samples: &live, hostTime: 1, nowNs: clock.nowNs)
        clock.advance(seconds: 2.5)
        capture.stop()

        let stallSnap = capture.metricsSnapshot()
        XCTAssertEqual(stallSnap.gapsOverOneSecond, 1)
        XCTAssertEqual(stallSnap.longestGapSeconds, 2.5, accuracy: 0.01)
    }

    // Silent-output callbacks must be counted per audio unit
    // while preserving the cumulative session total across unit replacements.
    func testVPIOSilentOutputCallbacksCountedPerUnitWithSessionTotal() throws {
        let clock = TestMonotonicClock(startNs: 90_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs }
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .on))
        var live = [Int16](repeating: 400, count: 512)
        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Unit #1 observes 7 silent-output callbacks.
        for _ in 0..<7 {
            capture.injectSilentOutputCallbackForTesting()
        }
        let unit1Diag = try XCTUnwrap(capture.audioUnitDiagnostics)
        XCTAssertEqual(unit1Diag.silentOutputCallbackCount, 7)
        XCTAssertEqual(unit1Diag.sessionSilentOutputCallbackCount, 7)

        // Replace the VPIO unit via a route sample-rate change.
        session.currentSampleRate = 44_100
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()
        XCTAssertEqual(runner.startCount, 2)

        // Before unit #2 receives any silent-output callbacks, current-unit count must be 0
        // while session total retains 7 from unit #1.
        let unit2BeforeDiag = try XCTUnwrap(capture.audioUnitDiagnostics)
        XCTAssertEqual(unit2BeforeDiag.silentOutputCallbackCount, 0)
        XCTAssertEqual(unit2BeforeDiag.sessionSilentOutputCallbackCount, 7)
        XCTAssertTrue(unit2BeforeDiag.silentOutputSummary.contains("0 callbacks on current unit"))

        // Unit #2 observes 3 silent-output callbacks -> current=3, session=10.
        for _ in 0..<3 {
            capture.injectSilentOutputCallbackForTesting()
        }
        let unit2AfterDiag = try XCTUnwrap(capture.audioUnitDiagnostics)
        XCTAssertEqual(unit2AfterDiag.silentOutputCallbackCount, 3)
        XCTAssertEqual(unit2AfterDiag.sessionSilentOutputCallbackCount, 10)
        capture.stop()
    }

    // Report actual UIKit background-task grant status, replace pending
    // action with resume when interruption ends during acquisition, keep a running unit alive on
    // `.invalid`, and still recover if the unit is already dead.
    func testInterruptionEndDuringPendingBackgroundTaskAndInvalidGrantHandling() throws {
        // 1. UIApplicationBackgroundTaskController reports actual grant status (false for .invalid, true for valid ID).
        final class GrantRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _results: [Bool] = []
            private var _endedIDs: [UIBackgroundTaskIdentifier] = []
            func recordResult(_ value: Bool) { lock.withLock { _results.append(value) } }
            func recordEnded(_ id: UIBackgroundTaskIdentifier) { lock.withLock { _endedIDs.append(id) } }
            var results: [Bool] { lock.withLock { _results } }
            var endedIDs: [UIBackgroundTaskIdentifier] { lock.withLock { _endedIDs } }
        }
        let recorder = GrantRecorder()
        var queuedIDs: [UIBackgroundTaskIdentifier] = [.invalid, UIBackgroundTaskIdentifier(rawValue: 7)]
        let realController = UIApplicationBackgroundTaskController(
            beginSystemTask: { _, _ in
                queuedIDs.isEmpty ? .invalid : queuedIDs.removeFirst()
            },
            endSystemTask: { id in
                recorder.recordEnded(id)
            }
        )

        let invalidExp = expectation(description: "UIKit .invalid reported as false")
        realController.begin(name: "InvalidCheck", expirationHandler: {}) { granted in
            recorder.recordResult(granted)
            invalidExp.fulfill()
        }
        wait(for: [invalidExp], timeout: 15.0)

        let validExp = expectation(description: "UIKit valid ID reported as true")
        realController.begin(name: "ValidCheck", expirationHandler: {}) { granted in
            recorder.recordResult(granted)
            validExp.fulfill()
        }
        wait(for: [validExp], timeout: 15.0)

        realController.end()
        let endExp = expectation(description: "UIKit end drained")
        DispatchQueue.main.async { endExp.fulfill() }
        wait(for: [endExp], timeout: 15.0)

        XCTAssertEqual(recorder.results, [false, true])
        XCTAssertEqual(recorder.endedIDs, [UIBackgroundTaskIdentifier(rawValue: 7)])

        // 2. Interruption ends while background-task acquisition is still pending:
        //    replace the pending action with resume and run it only after valid acquisition completes.
        let clock = TestMonotonicClock(startNs: 95_000_000_000)
        let session = FakeAudioSessionController()
        let runner = FakeAudioUnitRunner()
        let bgTasks = FakeBackgroundTaskController()
        bgTasks.deferCompletions = true

        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            backgroundTaskController: bgTasks,
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(initialDelaySeconds: 0.05, silentStartTimeoutSeconds: 0.5),
            initialAppActive: true,
            installSystemObservers: false
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .off))
        var live = [Int16](repeating: 450, count: 512)
        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        XCTAssertTrue(runner.isActive)

        let stopsBeforePendingResume = runner.stopCount
        let startsBeforePendingResume = runner.startCount
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        XCTAssertEqual(bgTasks.pendingCompletionCount, 1)
        XCTAssertTrue(runner.isActive)

        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()
        XCTAssertEqual(bgTasks.pendingCompletionCount, 1, "Resume must replace the pending action instead of issuing an unprotected stop")
        XCTAssertTrue(runner.isActive, "Unit must remain running until background-task acquisition completes")
        XCTAssertEqual(runner.stopCount, stopsBeforePendingResume)
        XCTAssertEqual(runner.startCount, startsBeforePendingResume)

        bgTasks.completeNextBegin(granted: true)
        capture.flushQueueForTesting()
        XCTAssertTrue(bgTasks.isActive)
        XCTAssertEqual(capture.state, .recovering, "Replaced resume action must run instead of entering .interrupted")
        XCTAssertEqual(runner.stopCount, stopsBeforePendingResume + 1)
        XCTAssertEqual(runner.startCount, startsBeforePendingResume + 1)
        XCTAssertTrue(runner.isActive)

        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        XCTAssertFalse(bgTasks.isActive)

        // 3. UIKit returns .invalid while unit is still running -> do NOT stop the running unit
        //    (both for replaced interruption-ended and for a route rebuild).
        let stopsBeforeInvalidResume = runner.stopCount
        let startsBeforeInvalidResume = runner.startCount
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()
        bgTasks.completeNextBegin(granted: false)
        capture.flushQueueForTesting()
        XCTAssertTrue(runner.isActive, "UIKit .invalid must not stop a unit that is still running")
        XCTAssertEqual(runner.stopCount, stopsBeforeInvalidResume)
        XCTAssertEqual(runner.startCount, startsBeforeInvalidResume)
        XCTAssertEqual(capture.state, .running)

        session.currentSampleRate = 44_100
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()
        bgTasks.completeNextBegin(granted: false)
        capture.flushQueueForTesting()
        XCTAssertTrue(runner.isActive, "UIKit .invalid must not stop a running unit during route rebuild")
        XCTAssertEqual(runner.stopCount, stopsBeforeInvalidResume)
        XCTAssertEqual(capture.state, .running)

        // 4. UIKit returns .invalid when the unit is already dead -> recover anyway!
        //    First stop the unit cleanly via a granted interruption, then fail resume start so
        //    recovery must schedule a retry even when UIKit returns .invalid.
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        bgTasks.completeNextBegin(granted: true)
        capture.flushQueueForTesting()
        XCTAssertFalse(runner.isActive)
        XCTAssertEqual(capture.state, .interrupted("Another app or call"))

        bgTasks.end()
        bgTasks.deferCompletions = false
        bgTasks.shouldGrant = false
        runner.queuedStartErrors = [AudioUnitRunnerError.osStatus(step: "start", status: -10851)]

        let startsBeforeDeadRecovery = runner.startCount
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()
        XCTAssertFalse(bgTasks.isActive)
        XCTAssertEqual(capture.state, .recovering)
        XCTAssertGreaterThanOrEqual(capture.scheduledRetryCount, 1)

        clock.advance(seconds: 0.05)
        XCTAssertTrue(capture.firePendingRestartForTesting())
        XCTAssertTrue(runner.isActive, "Already-dead unit must recover even when UIKit returns .invalid")
        XCTAssertGreaterThanOrEqual(runner.startCount, startsBeforeDeadRecovery + 2)

        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        capture.stop()
    }

    /// iOS stops the unit on an interruption but the unit object stays. With every background
    /// request refused, capture must still leave `.running` and come back after the interruption.
    func testRefusedBackgroundTaskDoesNotStrandUnitThatStoppedDelivering() throws {
        let clock = TestMonotonicClock(startNs: 1_000_000_000)
        let runner = FakeAudioUnitRunner()
        let bgTasks = FakeBackgroundTaskController()
        bgTasks.shouldGrant = false
        let session = FakeAudioSessionController()
        let capture = MicrophoneCapture(
            sessionFactory: { MockSessionAdapter(session) },
            runnerFactory: { runner },
            backgroundTaskController: bgTasks,
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(initialDelaySeconds: 0.05, silentStartTimeoutSeconds: 0.5),
            initialAppActive: true,
            installSystemObservers: false
        )
        capture.setDebugManualTimersForTesting(true)
        try capture.start(CaptureSettings(voiceProcessing: .off))
        var live = [Int16](repeating: 450, count: 512)
        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Interruption begins right after the last callback: refused grant, unit object still present.
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .interrupted("Another app or call"))
        XCTAssertFalse(runner.isActive)

        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()
        XCTAssertTrue(runner.isActive)
        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Callbacks stop without any notification: the watchdog must restart the dead unit.
        let stops = runner.stopCount
        clock.advance(seconds: 5)
        capture.runWatchdogTickForTesting()
        capture.flushQueueForTesting()
        XCTAssertEqual(runner.stopCount, stops + 1)
        XCTAssertEqual(capture.state, .recovering)
        capture.stop()
    }
}
