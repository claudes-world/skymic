// SPDX-License-Identifier: MIT

import AudioToolbox
import AVFoundation
import CMicCaptureRT
import Foundation
import os
import XCTest
@testable import MicCapture
import MicLinkCore

// MARK: - Test Doubles

private final class StreamTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _nowNs: UInt64

    init(startNs: UInt64 = 10_000_000_000) {
        self._nowNs = startNs
    }

    var nowNs: UInt64 {
        lock.withLock { _nowNs }
    }

    func advance(seconds: Double) {
        lock.withLock {
            _nowNs += UInt64(llround(seconds * 1_000_000_000.0))
        }
    }
}

private final class StreamTestBackgroundTasks: BackgroundTaskControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _deferCompletions = false
    private var _shouldGrant = true
    private var _pending: [@Sendable (Bool) -> Void] = []

    var deferCompletions: Bool {
        get { lock.withLock { _deferCompletions } }
        set { lock.withLock { _deferCompletions = newValue } }
    }
    var shouldGrant: Bool {
        get { lock.withLock { _shouldGrant } }
        set { lock.withLock { _shouldGrant = newValue } }
    }

    func begin(
        name: String,
        expirationHandler: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        let immediate: Bool? = lock.withLock {
            if _deferCompletions {
                _pending.append(completion)
                return nil
            }
            return _shouldGrant
        }
        if let immediate {
            completion(immediate)
        }
    }

    func completeNext(granted: Bool? = nil) {
        let item: (@Sendable (Bool) -> Void, Bool)? = lock.withLock {
            guard !_pending.isEmpty else { return nil }
            let c = _pending.removeFirst()
            return (c, granted ?? _shouldGrant)
        }
        if let (c, g) = item {
            c(g)
        }
    }

    func end() {}
}

private final class StreamTestSessionController: AudioSessionControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _recordPermissionDenied = false
    private var _isInputAvailable = true
    private var _isSystemInputMuted = false
    private var _sampleRate: Double = 48_000
    private var _ioBufferDurationSeconds: Double = 512.0 / 48_000.0
    private var _inputLatencySeconds: Double = 0.004
    private var _configureError: Error?
    private var _configureCallCount = 0

    var recordPermissionDenied: Bool {
        get { lock.withLock { _recordPermissionDenied } }
        set { lock.withLock { _recordPermissionDenied = newValue } }
    }
    var isInputAvailable: Bool {
        get { lock.withLock { _isInputAvailable } }
        set { lock.withLock { _isInputAvailable = newValue } }
    }
    var isSystemInputMuted: Bool {
        get { lock.withLock { _isSystemInputMuted } }
        set { lock.withLock { _isSystemInputMuted = newValue } }
    }
    var currentSampleRate: Double {
        get { lock.withLock { _sampleRate } }
        set { lock.withLock { _sampleRate = newValue } }
    }
    var currentIOBufferDurationSeconds: Double {
        get { lock.withLock { _ioBufferDurationSeconds } }
        set { lock.withLock { _ioBufferDurationSeconds = newValue } }
    }
    var currentInputLatencySeconds: Double {
        get { lock.withLock { _inputLatencySeconds } }
        set { lock.withLock { _inputLatencySeconds = newValue } }
    }
    var configureError: Error? {
        get { lock.withLock { _configureError } }
        set { lock.withLock { _configureError = newValue } }
    }
    var configureCallCount: Int {
        lock.withLock { _configureCallCount }
    }

    var isOtherAudioPlaying: Bool { false }
    var currentInputDescription: String { "Built-in Microphone" }
    var preferredInputSuppressedCount: Int { 0 }

    func configure(
        settings: CaptureSettings,
        activate: Bool,
        now: Double
    ) throws -> (voiceProcessingActive: Bool, sampleRate: Double) {
        try lock.withLock {
            _configureCallCount += 1
            if let error = _configureError {
                throw error
            }
            return (settings.voiceProcessing.isEnabled, _sampleRate)
        }
    }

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
        lock.withLock {
            AudioSessionSnapshot(
                trigger: trigger,
                category: "playAndRecord",
                mode: "default",
                options: ["mixWithOthers", "defaultToSpeaker", "allowBluetoothA2DP"],
                inputPort: "iPad Microphone (builtInMic)",
                outputPort: "Speaker (builtInSpeaker)",
                sampleRate: _sampleRate,
                ioBufferDurationSeconds: _ioBufferDurationSeconds,
                channelCount: 1
            )
        }
    }

    func deactivate() {}
    func resetAfterMediaServicesReset() {}
}

private enum TimelineEntry: Equatable, Sendable {
    case stream(StreamEvent)
    case unitStart
    case unitStop
    case unitAbandon
}

private final class TimelineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [TimelineEntry] = []

    func record(_ entry: TimelineEntry) {
        lock.withLock { _entries.append(entry) }
    }

    var entries: [TimelineEntry] {
        lock.withLock { _entries }
    }

    var streamEvents: [StreamEvent] {
        lock.withLock {
            _entries.compactMap {
                if case .stream(let event) = $0 { return event }
                return nil
            }
        }
    }
}

private final class InstrumentedAudioUnitRunner: AudioUnitRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _isActive = false
    private var _unitLatencyProvider: (Bool) -> Double = { _ in 0.0 }
    private var _queuedErrors: [Error] = []
    private var _startCount = 0
    private var _stopCount = 0
    private var _abandonCount = 0

    var lastDiagnostics: AudioUnitDiagnostics?
    var onMaxFramesPerSliceChanged: (@Sendable (UInt32) -> Void)?
    var timeline: TimelineRecorder?
    var onDidStartUnit: (() -> Void)?

    var isActive: Bool { lock.withLock { _isActive } }
    var startCount: Int { lock.withLock { _startCount } }
    var stopCount: Int { lock.withLock { _stopCount } }
    var abandonCount: Int { lock.withLock { _abandonCount } }

    func setUnitLatencyProvider(_ provider: @escaping (Bool) -> Double) {
        lock.withLock { _unitLatencyProvider = provider }
    }

    func enqueueErrors(_ errors: [Error]) {
        lock.withLock { _queuedErrors.append(contentsOf: errors) }
    }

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
        let (pendingError, unitLatency): (Error?, Double) = lock.withLock {
            _startCount += 1
            let err = _queuedErrors.isEmpty ? nil : _queuedErrors.removeFirst()
            return (err, _unitLatencyProvider(useVoiceProcessing))
        }

        if let pendingError, !isPostWillStartFailure(pendingError) {
            throw pendingError
        }

        let format = PCMFormat(sampleRate: sampleRate, channels: 1)
        _ = mic_rt_set_format(rtState, sampleRate, 1)

        let shouldProceed = onWillStart(format, unitLatency, true)
        guard shouldProceed else {
            onWillStopBeforeCleanup()
            mic_rt_detach_unit(rtState)
            return .cancelledBeforeStart
        }

        timeline?.record(.unitStart)
        onDidStartUnit?()

        if let pendingError {
            onWillStopBeforeCleanup()
            timeline?.record(.unitStop)
            mic_rt_detach_unit(rtState)
            throw pendingError
        }

        let diag = AudioUnitDiagnostics(
            useVoiceProcessing: useVoiceProcessing,
            outputBusEnabled: useVoiceProcessing,
            silentOutputConfigured: useVoiceProcessing,
            silentOutputCallbackCount: 0,
            requestedMaxFramesPerSlice: AudioUnitRunner.maxFramesPerSlice,
            maxFramesPerSliceSetStatus: 0,
            effectiveMaxFramesPerSlice: 4096
        )
        lock.withLock {
            _isActive = true
            lastDiagnostics = diag
        }
        return .started(AudioUnitStartResult(format: format, diagnostics: diag))
    }

    func stop(rtState: MicRTStateRef) {
        let wasActive = lock.withLock { () -> Bool in
            _stopCount += 1
            let prev = _isActive
            _isActive = false
            return prev
        }
        if wasActive {
            timeline?.record(.unitStop)
        }
        mic_rt_detach_unit(rtState)
    }

    func abandon(rtState: MicRTStateRef) {
        let wasActive = lock.withLock { () -> Bool in
            _abandonCount += 1
            let prev = _isActive
            _isActive = false
            return prev
        }
        if wasActive {
            timeline?.record(.unitAbandon)
        }
        mic_rt_detach_unit(rtState)
    }
}

/// Models a real Core Audio unit with a live callback thread per unit instance that synchronously
/// stops and joins on `stop()` before any replacement unit starts.
private final class ThreadedFakeAudioUnitRunner: AudioUnitRunning, @unchecked Sendable {
    private let stateLock = NSLock()
    private var _isActive = false
    private var _lastDiagnostics: AudioUnitDiagnostics?
    private var _startedVoiceProcessingModes: [Bool] = []
    private var activeThread: Thread?
    private var stopFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    private var threadExited: DispatchSemaphore?

    var lastDiagnostics: AudioUnitDiagnostics? { stateLock.withLock { _lastDiagnostics } }
    var startedVoiceProcessingModes: [Bool] { stateLock.withLock { _startedVoiceProcessingModes } }
    var onMaxFramesPerSliceChanged: (@Sendable (UInt32) -> Void)?
    var timeline: TimelineRecorder?

    var isActive: Bool { stateLock.withLock { _isActive } }

    deinit {
        stopCallbackThreadSync()
    }

    func start(
        useVoiceProcessing: Bool,
        sampleRate: Double,
        rtState: MicRTStateRef,
        onWillStart: (_ format: PCMFormat, _ unitLatencySeconds: Double, _ onDevice: Bool) -> Bool,
        onWillStopBeforeCleanup: () -> Void
    ) throws -> AudioUnitStartOutcome {
        stop(rtState: rtState)

        let format = PCMFormat(sampleRate: sampleRate, channels: 1)
        _ = mic_rt_set_format(rtState, sampleRate, 1)

        let shouldProceed = onWillStart(format, useVoiceProcessing ? 0.012 : 0.0, true)
        guard shouldProceed else {
            onWillStopBeforeCleanup()
            mic_rt_detach_unit(rtState)
            return .cancelledBeforeStart
        }

        timeline?.record(.unitStart)

        let localStop = OSAllocatedUnfairLock<Bool>(initialState: false)
        let exited = DispatchSemaphore(value: 0)
        let thread = Thread {
            var samples = [Int16](repeating: 1200, count: 256)
            var seq: UInt64 = 1
            while !localStop.withLock({ $0 }) {
                let nowNs = mic_rt_now_ns(rtState)
                samples.withUnsafeMutableBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    mic_rt_process_samples(rtState, base, UInt32(buf.count), seq, nowNs)
                }
                seq &+= 1
                usleep(100) // ~10 kHz callback rate for heavy concurrency without starving control threads
            }
            exited.signal()
        }
        thread.name = "ThreadedFakeAudioUnitIO"

        let diag = AudioUnitDiagnostics(
            useVoiceProcessing: useVoiceProcessing,
            outputBusEnabled: useVoiceProcessing,
            silentOutputConfigured: useVoiceProcessing,
            silentOutputCallbackCount: 0,
            requestedMaxFramesPerSlice: AudioUnitRunner.maxFramesPerSlice,
            maxFramesPerSliceSetStatus: 0,
            effectiveMaxFramesPerSlice: 4096
        )

        stateLock.withLock {
            self.stopFlag = localStop
            self.threadExited = exited
            self.activeThread = thread
            self._isActive = true
            self._lastDiagnostics = diag
            self._startedVoiceProcessingModes.append(useVoiceProcessing)
        }
        thread.start()

        return .started(AudioUnitStartResult(format: format, diagnostics: diag))
    }

    func stop(rtState: MicRTStateRef) {
        let wasActive = stopCallbackThreadSync()
        if wasActive {
            timeline?.record(.unitStop)
        }
        mic_rt_detach_unit(rtState)
    }

    func abandon(rtState: MicRTStateRef) {
        let wasActive = stopCallbackThreadSync()
        if wasActive {
            timeline?.record(.unitAbandon)
        }
        mic_rt_detach_unit(rtState)
    }

    @discardableResult
    private func stopCallbackThreadSync() -> Bool {
        let (wasActive, flag, sem): (Bool, OSAllocatedUnfairLock<Bool>, DispatchSemaphore?) = stateLock.withLock {
            let prev = _isActive
            _isActive = false
            let f = stopFlag
            let s = threadExited
            activeThread = nil
            threadExited = nil
            return (prev, f, s)
        }
        flag.withLock { $0 = true }
        sem?.wait()
        return wasActive
    }
}

/// Tracks retirement, in-flight execution, and immediate deallocation of a sink closure across `replaceSink`.
private final class SinkToken: @unchecked Sendable {
    static let liveCount = OSAllocatedUnfairLock<Int>(initialState: 0)

    private let state = OSAllocatedUnfairLock<(retired: Bool, inFlight: Int, calls: Int, postRetireCalls: Int, inFlightAtRetire: Int)>(
        initialState: (false, 0, 0, 0, 0)
    )

    init() {
        Self.liveCount.withLock { $0 += 1 }
    }

    deinit {
        Self.liveCount.withLock { $0 -= 1 }
    }

    func withActiveCall(_ body: () -> Void = {}) {
        state.withLock { s in
            s.calls += 1
            s.inFlight += 1
            if s.retired {
                s.postRetireCalls += 1
            }
        }
        body()
        state.withLock { s in
            s.inFlight -= 1
            if s.retired {
                s.postRetireCalls += 1
            }
        }
    }

    func markRetired() {
        state.withLock { s in
            s.retired = true
            s.inFlightAtRetire += s.inFlight
        }
    }

    var calls: Int { state.withLock { $0.calls } }
    var violations: Int { state.withLock { $0.postRetireCalls + $0.inFlightAtRetire } }
}

// MARK: - Tests

final class AudioCaptureStreamTests: XCTestCase {
    private func assertBalancedAndOrdered(
        _ timeline: [TimelineEntry],
        expectStoppedAtEnd: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var streamStarted = false
        var unitRunning = false
        var startCount = 0
        var stopCount = 0

        for (index, entry) in timeline.enumerated() {
            switch entry {
            case .stream(.willStart):
                XCTAssertFalse(streamStarted, "willStart while already started at index \(index): \(timeline)", file: file, line: line)
                XCTAssertFalse(unitRunning, "willStart while unit still running at index \(index): \(timeline)", file: file, line: line)
                streamStarted = true
                startCount += 1
            case .stream(.willStop):
                XCTAssertTrue(streamStarted, "willStop without matching willStart at index \(index): \(timeline)", file: file, line: line)
                streamStarted = false
                stopCount += 1
            case .unitStart:
                XCTAssertTrue(streamStarted, "unit started before willStart at index \(index): \(timeline)", file: file, line: line)
                XCTAssertFalse(unitRunning, "unit started while already running at index \(index): \(timeline)", file: file, line: line)
                unitRunning = true
            case .unitStop, .unitAbandon:
                XCTAssertFalse(streamStarted, "unit stopped/abandoned before willStop at index \(index): \(timeline)", file: file, line: line)
                unitRunning = false
            }
        }

        if expectStoppedAtEnd {
            XCTAssertFalse(streamStarted, "Unbalanced stream events at end: \(timeline)", file: file, line: line)
            XCTAssertFalse(unitRunning, "Unit still running at end: \(timeline)", file: file, line: line)
            XCTAssertEqual(startCount, stopCount, "Mismatched willStart (\(startCount)) vs willStop (\(stopCount))", file: file, line: line)
        }
    }

    // 1. AudioCaptureStream conformance, timing property, and session + unit latency hooks.
    func testConformsToAudioCaptureStreamAndReportsTimingAndLatencyHooks() throws {
        let session = StreamTestSessionController()
        session.currentSampleRate = 48_000
        session.currentIOBufferDurationSeconds = 512.0 / 48_000.0
        session.currentInputLatencySeconds = 0.0045

        let runner = InstrumentedAudioUnitRunner()
        runner.setUnitLatencyProvider { useVP in
            useVP ? 0.012 : 0.001
        }
        let timeline = TimelineRecorder()
        runner.timeline = timeline

        let capture = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: { runner }
        )

        // Verify protocol conformance via existential.
        let stream: any AudioCaptureStream = capture

        let observedTimingInsideWillStart = OSAllocatedUnfairLock<[StreamTiming]>(initialState: [])
        stream.onStreamEvent = { [weak capture] event in
            timeline.record(.stream(event))
            if case .willStart = event, let capture {
                // Reading capture.timing reentrantly inside onStreamEvent must not deadlock
                // and must already reflect the unit that is starting.
                observedTimingInsideWillStart.withLock { $0.append(capture.timing) }
            }
        }

        try stream.start(CaptureSettings(voiceProcessing: .off))
        let expectedRemoteTiming = StreamTiming(
            PCMFormat(sampleRate: 48_000, channels: 1),
            buffer: 512.0 / 48_000.0,
            latency: 0.0055
        )
        XCTAssertEqual(stream.timing, expectedRemoteTiming)
        XCTAssertEqual(observedTimingInsideWillStart.withLock { $0 }, [expectedRemoteTiming])

        var live = [Int16](repeating: 400, count: 512)
        capture.injectCallbackForTesting(samples: &live)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(stream.state, .running)

        // Switch to VoiceProcessingIO with a new session buffer duration and latency.
        session.currentIOBufferDurationSeconds = 480.0 / 48_000.0
        session.currentInputLatencySeconds = 0.006
        stream.apply(CaptureSettings(voiceProcessing: .on))
        capture.flushQueueForTesting()

        let expectedVPIOTiming = StreamTiming(
            PCMFormat(sampleRate: 48_000, channels: 1),
            buffer: 480.0 / 48_000.0,
            latency: 0.006 + 0.012
        )
        XCTAssertEqual(stream.timing, expectedVPIOTiming)
        XCTAssertEqual(stream.timing.latencySeconds, 0.018, accuracy: 1e-12)
        XCTAssertEqual(observedTimingInsideWillStart.withLock { $0 }, [expectedRemoteTiming, expectedVPIOTiming])

        stream.stop()
        assertBalancedAndOrdered(timeline.entries)
        XCTAssertEqual(timeline.streamEvents, [
            .willStart(expectedRemoteTiming, onDevice: true),
            .willStop,
            .willStart(expectedVPIOTiming, onDevice: true),
            .willStop,
        ])
    }

    // 2. Deterministic quiescence proof: replaceSink blocks until an in-flight callback exits the old sink.
    func testReplaceSinkBlocksUntilInFlightCallbackExitsPreviousSink() throws {
        let session = StreamTestSessionController()
        let runner = InstrumentedAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: { runner }
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .off))

        let enteredSinkA = DispatchSemaphore(value: 0)
        let allowSinkAExit = DispatchSemaphore(value: 0)
        let callbackDone = DispatchSemaphore(value: 0)
        let controlStarted = DispatchSemaphore(value: 0)
        let replaceDone = DispatchSemaphore(value: 0)
        let replaceCompleted = OSAllocatedUnfairLock<Bool>(initialState: false)

        let tokenA = SinkToken()
        let tokenB = SinkToken()

        capture.replaceSink { _, _, _, _ in
            tokenA.withActiveCall {
                enteredSinkA.signal()
                allowSinkAExit.wait()
            }
        }

        // Start a simulated audio-thread callback that holds inside sinkA.
        let audioThread = Thread {
            var samples = [Int16](repeating: 300, count: 480)
            capture.injectCallbackForTesting(samples: &samples)
            callbackDone.signal()
        }
        audioThread.start()
        XCTAssertEqual(enteredSinkA.wait(timeout: .now() + 15.0), .success)

        // Start replaceSink(sinkB) on a control thread; it MUST wait until sinkA exits.
        let controlThread = Thread {
            controlStarted.signal()
            capture.replaceSink { _, _, _, _ in
                tokenB.withActiveCall()
            }
            tokenA.markRetired()
            replaceCompleted.withLock { $0 = true }
            replaceDone.signal()
        }
        controlThread.start()
        XCTAssertEqual(controlStarted.wait(timeout: .now() + 15.0), .success)

        // Confirm replaceSink has NOT returned while sinkA is still executing.
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertFalse(replaceCompleted.withLock { $0 }, "replaceSink must not return while previous sink is executing")

        // Allow sinkA to exit; replaceSink must now finish promptly.
        allowSinkAExit.signal()
        XCTAssertEqual(replaceDone.wait(timeout: .now() + 15.0), .success)
        XCTAssertEqual(callbackDone.wait(timeout: .now() + 15.0), .success)
        XCTAssertTrue(replaceCompleted.withLock { $0 })

        // Subsequent callbacks must invoke sinkB only, never retired sinkA.
        var samples = [Int16](repeating: 300, count: 480)
        capture.injectCallbackForTesting(samples: &samples)
        capture.injectCallbackForTesting(samples: &samples)
        XCTAssertEqual(tokenA.calls, 1)
        XCTAssertEqual(tokenA.violations, 0)
        XCTAssertEqual(tokenB.calls, 2)

        // Detach sink while running; tokenB must be quiesced and never called again.
        capture.replaceSink(nil)
        tokenB.markRetired()
        capture.injectCallbackForTesting(samples: &samples)
        XCTAssertEqual(tokenB.calls, 2)
        XCTAssertEqual(tokenB.violations, 0)

        capture.stop()
    }

    // 3. Stress test: 2,500+ replacements under continuously running callbacks, verifying zero
    //    post-return invocations and immediate reclamation (no retired-sink accumulation).
    func testReplaceSinkStress2500ReplacementsUnderRunningCallbacks() throws {
        let session = StreamTestSessionController()
        let runner = InstrumentedAudioUnitRunner()
        let capture = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: { runner }
        )
        capture.setDebugManualTimersForTesting(true)

        try capture.start(CaptureSettings(voiceProcessing: .off))

        let stopAudio = OSAllocatedUnfairLock<Bool>(initialState: false)
        let totalCallbacks = OSAllocatedUnfairLock<Int>(initialState: 0)
        let postReturnCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let audioStarted = DispatchSemaphore(value: 0)
        let workersDone = DispatchGroup()

        let baselineLiveTokens = SinkToken.liveCount.withLock { $0 }

        // Spawn a continuous audio-callback producer thread hammering CMicCaptureRT
        // while 2,500 sink replacements run concurrently.
        workersDone.enter()
        let audioThread = Thread {
            var samples = [Int16](repeating: 500, count: 256)
            var hostTime: UInt64 = 1
            var signalledStart = false
            while !stopAudio.withLock({ $0 }) {
                capture.injectCallbackForTesting(samples: &samples, hostTime: hostTime)
                hostTime &+= 1
                let count = totalCallbacks.withLock { c -> Int in
                    c += 1
                    return c
                }
                if !signalledStart && count >= 1 {
                    signalledStart = true
                    audioStarted.signal()
                }
            }
            workersDone.leave()
        }
        audioThread.name = "StressAudioWorker"
        audioThread.start()
        XCTAssertEqual(audioStarted.wait(timeout: .now() + 15.0), .success, "Audio worker thread must start before replacements begin")

        // Perform 2,500 sink replacements while callbacks hammer the RT path.
        let replacementCount = 2_500
        var previousToken: SinkToken?
        for i in 0..<replacementCount {
            if i % 11 == 0 {
                capture.replaceSink(nil)
                if let prev = previousToken {
                    prev.markRetired()
                    if prev.violations > 0 {
                        postReturnCalls.withLock { $0 += prev.violations }
                    }
                    previousToken = nil
                }
            } else {
                let token = SinkToken()
                capture.replaceSink { [token] _, _, _, _ in
                    token.withActiveCall()
                    if token.violations > 0 {
                        postReturnCalls.withLock { $0 += 1 }
                    }
                }
                if let prev = previousToken {
                    prev.markRetired()
                    if prev.violations > 0 {
                        postReturnCalls.withLock { $0 += prev.violations }
                    }
                }
                previousToken = token
            }
        }

        // Detach final sink while callbacks are STILL running: live tokens must drop to baseline immediately
        // (proving retired sinks are freed immediately rather than held until unit stop).
        capture.replaceSink(nil)
        if let prev = previousToken {
            prev.markRetired()
            XCTAssertEqual(prev.violations, 0)
            previousToken = nil
        }

        XCTAssertEqual(
            SinkToken.liveCount.withLock { $0 },
            baselineLiveTokens,
            "All replaced sinks must be released immediately on replaceSink(nil) even while unit is active"
        )

        // Ensure the audio thread executes > 1,000 callbacks even if preempted during the swap loop.
        let cbDeadline = Date().addingTimeInterval(30.0)
        while totalCallbacks.withLock({ $0 }) <= 1_000 && Date() < cbDeadline {
            usleep(1_000)
        }

        stopAudio.withLock { $0 = true }
        XCTAssertEqual(workersDone.wait(timeout: .now() + 30.0), .success)

        XCTAssertGreaterThan(totalCallbacks.withLock { $0 }, 1_000, "Stress test must execute real concurrent callbacks")
        XCTAssertEqual(postReturnCalls.withLock { $0 }, 0, "Retired sink was called after replaceSink returned")

        capture.stop()
    }

    // 4. Stress test: 2,500 replacements while the unit is concurrently restarting AND while
    //    onStreamEvent itself calls replaceSink on every willStart / willStop!
    func testReplaceSinkStress2500ReplacementsDuringConcurrentRestartsAndStreamEvents() throws {
        let session = StreamTestSessionController()
        let runner = ThreadedFakeAudioUnitRunner()
        let timeline = TimelineRecorder()
        runner.timeline = timeline

        let capture = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: { runner },
            restartPolicy: RestartPolicy(maxRestartsInWindow: 500, windowSeconds: 10.0),
            missingInputDebounceSeconds: 0
        )
        capture.setDebugManualTimersForTesting(true)

        let postReturnCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let eventSinkLock = NSLock()
        var lastEventToken: SinkToken?

        capture.onStreamEvent = { [weak capture] event in
            timeline.record(.stream(event))
            guard let capture else { return }
            switch event {
            case .willStart:
                let token = SinkToken()
                capture.replaceSink { [token] _, _, _, _ in
                    token.withActiveCall()
                    if token.violations > 0 {
                        postReturnCalls.withLock { $0 += 1 }
                    }
                }
                eventSinkLock.withLock {
                    if let prev = lastEventToken {
                        prev.markRetired()
                        if prev.violations > 0 {
                            postReturnCalls.withLock { $0 += prev.violations }
                        }
                    }
                    lastEventToken = token
                }
            case .willStop:
                capture.replaceSink(nil)
                eventSinkLock.withLock {
                    if let prev = lastEventToken {
                        prev.markRetired()
                        if prev.violations > 0 {
                            postReturnCalls.withLock { $0 += prev.violations }
                        }
                    }
                    lastEventToken = nil
                }
            }
        }

        try capture.start(CaptureSettings(voiceProcessing: .off))

        let group = DispatchGroup()

        // Thread 1: 2,500 rapid replaceSink calls from outside onStreamEvent.
        group.enter()
        let replacerThread = Thread {
            var prior: SinkToken?
            for i in 0..<2_500 {
                if i % 7 == 0 {
                    capture.replaceSink(nil)
                    if let p = prior {
                        p.markRetired()
                        if p.violations > 0 {
                            postReturnCalls.withLock { $0 += p.violations }
                        }
                        prior = nil
                    }
                } else {
                    let next = SinkToken()
                    capture.replaceSink { [next] _, _, _, _ in
                        next.withActiveCall()
                        if next.violations > 0 {
                            postReturnCalls.withLock { $0 += 1 }
                        }
                    }
                    if let p = prior {
                        p.markRetired()
                        if p.violations > 0 {
                            postReturnCalls.withLock { $0 += p.violations }
                        }
                    }
                    prior = next
                }
            }
            capture.replaceSink(nil)
            if let p = prior {
                p.markRetired()
                if p.violations > 0 {
                    postReturnCalls.withLock { $0 += p.violations }
                }
            }
            group.leave()
        }
        replacerThread.name = "StressReplacer"
        replacerThread.start()

        // Thread 2: Repeatedly restart the unit via route sample-rate changes, VP toggles, interruptions, and resizes.
        group.enter()
        let restarterThread = Thread {
            for round in 0..<20 {
                switch round % 4 {
                case 0:
                    session.currentSampleRate = (round % 8 == 0) ? 44_100 : 48_000
                    capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
                    capture.flushQueueForTesting()
                case 1:
                    capture.apply(CaptureSettings(voiceProcessing: (round / 4).isMultiple(of: 2) ? .on : .off))
                    capture.flushQueueForTesting()
                case 2:
                    capture.handleInterruptionEvent(type: .began, reason: .default)
                    capture.flushQueueForTesting()
                    capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
                    capture.flushQueueForTesting()
                default:
                    let targetFrames = AudioUnitRunner.maxFramesPerSlice + UInt32((round + 1) * 256)
                    capture.handleMaxFramesPerSliceChanged(targetFrames)
                    capture.flushQueueForTesting()
                }
                usleep(500)
            }
            group.leave()
        }
        restarterThread.name = "StressRestarter"
        restarterThread.start()

        XCTAssertEqual(group.wait(timeout: .now() + 45.0), .success)
        capture.stop()

        XCTAssertEqual(postReturnCalls.withLock { $0 }, 0, "No sink may be called after replaceSink returns")
        assertBalancedAndOrdered(timeline.entries)
        XCTAssertGreaterThanOrEqual(timeline.streamEvents.count, 20)
        let vpModes = runner.startedVoiceProcessingModes
        XCTAssertTrue(vpModes.contains(false), "Stress run must start the runner with voice processing off")
        XCTAssertTrue(vpModes.contains(true), "Stress run must start the runner with voice processing on")
        XCTAssertGreaterThanOrEqual(vpModes.filter { $0 }.count, 2, "Voice processing must start enabled multiple times during stress run")
        XCTAssertGreaterThanOrEqual(vpModes.filter { !$0 }.count, 2, "Voice processing must start disabled multiple times during stress run")
    }

    // 5. Calling replaceSink and reentrant stop() from inside onStreamEvent.
    func testReplaceSinkAndReentrantStopInsideStreamEvent() throws {
        let session = StreamTestSessionController()
        let runner = InstrumentedAudioUnitRunner()
        let timeline = TimelineRecorder()
        runner.timeline = timeline

        let capture = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: { runner }
        )

        let sink1Calls = OSAllocatedUnfairLock<Int>(initialState: 0)
        var installedBeforeUnitStart = false

        runner.onDidStartUnit = {
            // When the unit starts, the sink installed inside willStart must already be active.
            installedBeforeUnitStart = (capture.sink != nil)
        }

        capture.onStreamEvent = { [weak capture] event in
            timeline.record(.stream(event))
            guard let capture else { return }
            switch event {
            case .willStart(let timing, _):
                XCTAssertEqual(capture.timing, timing)
                XCTAssertEqual(capture.format, timing.format)
                capture.replaceSink { _, _, _, _ in
                    sink1Calls.withLock { $0 += 1 }
                }
            case .willStop:
                capture.replaceSink(nil)
            }
        }

        try capture.start(CaptureSettings(voiceProcessing: .off))
        XCTAssertTrue(installedBeforeUnitStart, "replaceSink inside willStart must install sink before unit starts")

        var live = [Int16](repeating: 300, count: 480)
        capture.injectCallbackForTesting(samples: &live)
        XCTAssertEqual(sink1Calls.withLock { $0 }, 1)

        capture.stop()
        XCTAssertNil(capture.sink)
        assertBalancedAndOrdered(timeline.entries)

        // Now test reentrant capture.stop() from inside willStart -> unit must NOT start, events stay balanced!
        let timeline2 = TimelineRecorder()
        let runner2 = InstrumentedAudioUnitRunner()
        runner2.timeline = timeline2
        var unitStartedDespiteStop = false
        runner2.onDidStartUnit = { unitStartedDespiteStop = true }

        let capture2 = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: { runner2 }
        )
        capture2.onStreamEvent = { [weak capture2] event in
            timeline2.record(.stream(event))
            if case .willStart = event {
                capture2?.stop()
            }
        }

        try capture2.start(CaptureSettings(voiceProcessing: .off))
        XCTAssertFalse(unitStartedDespiteStop, "Reentrant stop() inside willStart must prevent AudioOutputUnitStart")
        XCTAssertEqual(capture2.state, .off)
        XCTAssertFalse(runner2.isActive)
        assertBalancedAndOrdered(timeline2.entries)
        XCTAssertEqual(timeline2.streamEvents.count, 2)
    }

    // 5a. Reentrant stop() inside .willStop during rebuild (route rate change, settings apply,
    //     buffer resize) must keep .off permanently without reconfiguring or restarting.
    func testReentrantStopInsideWillStopDuringRebuildPersistsOff() throws {
        // Case A: Route sample-rate change rebuild (`reconfigureAndRestartUnitLocked`).
        do {
            let clock = StreamTestClock(startNs: 100_000_000_000)
            let session = StreamTestSessionController()
            let runner = InstrumentedAudioUnitRunner()
            let timeline = TimelineRecorder()
            runner.timeline = timeline

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { runner },
                nowNsProvider: { clock.nowNs },
                missingInputDebounceSeconds: 0
            )

            var live = [Int16](repeating: 300, count: 480)
            let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
            capture.onStreamEvent = { [weak capture] event in
                timeline.record(.stream(event))
                if case .willStop = event {
                    let shouldStop = stopOnNextWillStop.withLock { flag -> Bool in
                        let v = flag
                        flag = false
                        return v
                    }
                    if shouldStop {
                        capture?.stop()
                    }
                }
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            clock.advance(seconds: 0.01)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()
            XCTAssertEqual(capture.state, .running)
            let configuresBefore = session.configureCallCount
            let startsBefore = runner.startCount

            stopOnNextWillStop.withLock { $0 = true }
            session.currentSampleRate = 44_100
            capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
            capture.flushQueueForTesting()

            XCTAssertEqual(capture.state, .off, "Route-change rebuild must not overwrite .off with .recovering")
            XCTAssertFalse(capture.isSessionWanted)
            XCTAssertFalse(runner.isActive)
            XCTAssertEqual(session.configureCallCount, configuresBefore, "Session must not be reconfigured after reentrant stop()")
            XCTAssertEqual(runner.startCount, startsBefore)
            assertBalancedAndOrdered(timeline.entries)
        }

        // Case B: Settings change rebuild (`apply` -> `reconfigureAndRestartUnitLocked`).
        do {
            let clock = StreamTestClock(startNs: 110_000_000_000)
            let session = StreamTestSessionController()
            let runner = InstrumentedAudioUnitRunner()
            let timeline = TimelineRecorder()
            runner.timeline = timeline

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { runner },
                nowNsProvider: { clock.nowNs }
            )

            var live = [Int16](repeating: 300, count: 480)
            let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
            capture.onStreamEvent = { [weak capture] event in
                timeline.record(.stream(event))
                if case .willStop = event {
                    let shouldStop = stopOnNextWillStop.withLock { flag -> Bool in
                        let v = flag
                        flag = false
                        return v
                    }
                    if shouldStop {
                        capture?.stop()
                    }
                }
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            clock.advance(seconds: 0.01)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()
            XCTAssertEqual(capture.state, .running)
            let configuresBefore = session.configureCallCount
            let startsBefore = runner.startCount

            stopOnNextWillStop.withLock { $0 = true }
            capture.apply(CaptureSettings(voiceProcessing: .on))
            capture.flushQueueForTesting()

            XCTAssertEqual(capture.state, .off, "Settings rebuild must not overwrite .off with .recovering")
            XCTAssertFalse(capture.isSessionWanted)
            XCTAssertFalse(runner.isActive)
            XCTAssertEqual(session.configureCallCount, configuresBefore)
            XCTAssertEqual(runner.startCount, startsBefore)
            assertBalancedAndOrdered(timeline.entries)
        }

        // Case C: Buffer resize rebuild (`resizeBufferAndRestartLocked`).
        do {
            let clock = StreamTestClock(startNs: 120_000_000_000)
            let session = StreamTestSessionController()
            let runner = InstrumentedAudioUnitRunner()
            let timeline = TimelineRecorder()
            runner.timeline = timeline

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { runner },
                nowNsProvider: { clock.nowNs }
            )

            var live = [Int16](repeating: 300, count: 480)
            let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
            capture.onStreamEvent = { [weak capture] event in
                timeline.record(.stream(event))
                if case .willStop = event {
                    let shouldStop = stopOnNextWillStop.withLock { flag -> Bool in
                        let v = flag
                        flag = false
                        return v
                    }
                    if shouldStop {
                        capture?.stop()
                    }
                }
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            clock.advance(seconds: 0.01)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()
            XCTAssertEqual(capture.state, .running)
            let capacityBefore = capture.metricsSnapshot().bufferCapacityFrames
            let startsBefore = runner.startCount

            stopOnNextWillStop.withLock { $0 = true }
            capture.handleMaxFramesPerSliceChanged(capacityBefore + 2048)
            capture.flushQueueForTesting()

            XCTAssertEqual(capture.state, .off, "Buffer-resize rebuild must not overwrite .off with .recovering")
            XCTAssertFalse(capture.isSessionWanted)
            XCTAssertFalse(runner.isActive)
            XCTAssertEqual(capture.metricsSnapshot().bufferCapacityFrames, capacityBefore, "Buffer must not resize after reentrant stop()")
            XCTAssertEqual(runner.startCount, startsBefore)
            assertBalancedAndOrdered(timeline.entries)
        }
    }

    // 5b. Reentrant stop() inside .willStop during backoff restart (`scheduleRestartLocked`)
    //     must keep .off permanently and schedule no retry.
    func testReentrantStopInsideWillStopDuringBackoffPersistsOff() throws {
        let clock = StreamTestClock(startNs: 130_000_000_000)
        let session = StreamTestSessionController()
        let runner = InstrumentedAudioUnitRunner()
        let timeline = TimelineRecorder()
        runner.timeline = timeline

        let capture = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(
                maxRestartsInWindow: 5,
                windowSeconds: 10.0,
                initialDelaySeconds: 0.01,
                silentStartTimeoutSeconds: 0.08
            )
        )
        capture.setDebugManualTimersForTesting(true)

        var live = [Int16](repeating: 300, count: 480)
        let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
        capture.onStreamEvent = { [weak capture] event in
            timeline.record(.stream(event))
            if case .willStop = event {
                let shouldStop = stopOnNextWillStop.withLock { flag -> Bool in
                    let v = flag
                    flag = false
                    return v
                }
                if shouldStop {
                    capture?.stop()
                }
            }
        }

        try capture.start(CaptureSettings(voiceProcessing: .off))
        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        let configuresBefore = session.configureCallCount
        let startsBefore = runner.startCount

        // Trigger stall backoff recovery (`scheduleRestartLocked`).
        stopOnNextWillStop.withLock { $0 = true }
        clock.advance(seconds: 1.5)
        capture.runWatchdogTickForTesting()

        XCTAssertEqual(capture.state, .off, "Backoff path must not overwrite .off with .recovering")
        XCTAssertFalse(capture.isSessionWanted)
        XCTAssertFalse(runner.isActive)
        XCTAssertEqual(capture.scheduledRetryCount, 0, "Backoff must not schedule a retry after reentrant stop()")
        XCTAssertFalse(capture.hasPendingRestartForTesting)
        XCTAssertFalse(capture.firePendingRestartForTesting())
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .off)
        XCTAssertEqual(session.configureCallCount, configuresBefore)
        XCTAssertEqual(runner.startCount, startsBefore)
        assertBalancedAndOrdered(timeline.entries)
    }

    // 5c. Reentrant stop() inside .willStop during interruption (.began) must keep .off
    //     permanently and must not start the interruption retry timer.
    func testReentrantStopInsideWillStopDuringInterruptionPersistsOff() throws {
        for reason: AVAudioSession.InterruptionReason in [.default, .builtInMicMuted] {
            let clock = StreamTestClock(startNs: 140_000_000_000)
            let session = StreamTestSessionController()
            let runner = InstrumentedAudioUnitRunner()
            let timeline = TimelineRecorder()
            runner.timeline = timeline

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { runner },
                nowNsProvider: { clock.nowNs },
                interruptionRetryIntervalSeconds: 0.02
            )

            var live = [Int16](repeating: 300, count: 480)
            let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
            capture.onStreamEvent = { [weak capture] event in
                timeline.record(.stream(event))
                if case .willStop = event {
                    let shouldStop = stopOnNextWillStop.withLock { flag -> Bool in
                        let v = flag
                        flag = false
                        return v
                    }
                    if shouldStop {
                        capture?.stop()
                    }
                }
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            clock.advance(seconds: 0.01)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()
            XCTAssertEqual(capture.state, .running)
            let configuresBefore = session.configureCallCount
            let startsBefore = runner.startCount

            stopOnNextWillStop.withLock { $0 = true }
            capture.handleInterruptionEvent(type: .began, reason: reason)
            capture.flushQueueForTesting()

            XCTAssertEqual(capture.state, .off, "Interruption must not overwrite .off for reason \(reason)")
            XCTAssertFalse(capture.isSessionWanted)
            XCTAssertFalse(runner.isActive)

            // Wait past interruption retry interval and verify no timer wakes up or changes state.
            Thread.sleep(forTimeInterval: 0.06)
            capture.flushQueueForTesting()
            XCTAssertEqual(capture.state, .off)
            XCTAssertEqual(session.configureCallCount, configuresBefore)
            XCTAssertEqual(runner.startCount, startsBefore)
            assertBalancedAndOrdered(timeline.entries)
        }
    }

    // 5d. exhaustive audit: Reentrant stop() inside .willStop / onFormatChange across
    //     input loss, budget exhaustion, media reset, direct re-start, and onFormatChange must keep .off.
    func testReentrantStopInsideAllOtherEventEmittingPathsPersistsOff() throws {
        // 1. Input loss (`enterNoInputAvailableLocked`).
        do {
            let clock = StreamTestClock(startNs: 150_000_000_000)
            let session = StreamTestSessionController()
            let runner = InstrumentedAudioUnitRunner()
            let timeline = TimelineRecorder()
            runner.timeline = timeline

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { runner },
                nowNsProvider: { clock.nowNs },
                missingInputDebounceSeconds: 0,
                missingInputRetryDelays: [0.02]
            )

            var live = [Int16](repeating: 300, count: 480)
            let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
            capture.onStreamEvent = { [weak capture] event in
                timeline.record(.stream(event))
                if case .willStop = event, stopOnNextWillStop.withLock({ let v = $0; $0 = false; return v }) {
                    capture?.stop()
                }
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            clock.advance(seconds: 0.01)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()
            let configuresBefore = session.configureCallCount

            stopOnNextWillStop.withLock { $0 = true }
            session.isInputAvailable = false
            capture.handleRouteChangeEvent(reason: .oldDeviceUnavailable)
            capture.flushQueueForTesting()

            XCTAssertEqual(capture.state, .off, "Input loss must not overwrite .off with .noInputAvailable")
            Thread.sleep(forTimeInterval: 0.05)
            session.isInputAvailable = true
            capture.flushQueueForTesting()
            XCTAssertEqual(capture.state, .off)
            XCTAssertEqual(session.configureCallCount, configuresBefore)
            assertBalancedAndOrdered(timeline.entries)
        }

        // 2. Restart budget exhaustion (`handleRestartBudgetExhaustedLocked`).
        do {
            let clock = StreamTestClock(startNs: 160_000_000_000)
            let session = StreamTestSessionController()
            let runner = InstrumentedAudioUnitRunner()
            let timeline = TimelineRecorder()
            runner.timeline = timeline

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { runner },
                nowNsProvider: { clock.nowNs },
                restartPolicy: RestartPolicy(maxRestartsInWindow: 0, windowSeconds: 10.0)
            )

            var live = [Int16](repeating: 300, count: 480)
            let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
            capture.onStreamEvent = { [weak capture] event in
                timeline.record(.stream(event))
                if case .willStop = event, stopOnNextWillStop.withLock({ let v = $0; $0 = false; return v }) {
                    capture?.stop()
                }
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            clock.advance(seconds: 0.01)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()

            stopOnNextWillStop.withLock { $0 = true }
            session.currentSampleRate = 44_100
            capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
            capture.flushQueueForTesting()

            XCTAssertEqual(capture.state, .off, "Budget exhaustion must not overwrite .off with .hardwareFailure")
            XCTAssertFalse(capture.isSessionWanted)
            assertBalancedAndOrdered(timeline.entries)
        }

        // 3. Media services reset (`handleMediaServicesResetEvent`).
        do {
            let clock = StreamTestClock(startNs: 170_000_000_000)
            let session = StreamTestSessionController()
            let timeline = TimelineRecorder()

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: {
                    let r = InstrumentedAudioUnitRunner()
                    r.timeline = timeline
                    return r
                },
                nowNsProvider: { clock.nowNs }
            )

            var live = [Int16](repeating: 300, count: 480)
            let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
            capture.onStreamEvent = { [weak capture] event in
                timeline.record(.stream(event))
                if case .willStop = event, stopOnNextWillStop.withLock({ let v = $0; $0 = false; return v }) {
                    capture?.stop()
                }
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            clock.advance(seconds: 0.01)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()

            stopOnNextWillStop.withLock { $0 = true }
            capture.handleMediaServicesResetEvent()
            capture.flushQueueForTesting()

            XCTAssertEqual(capture.state, .off, "Media services reset must not overwrite .off with .needsUserStart")
            XCTAssertEqual(capture.mediaResetCount, 0)
            assertBalancedAndOrdered(timeline.entries)
        }

        // 4. Direct re-start (`start(_:)`) while already running.
        do {
            let session = StreamTestSessionController()
            let runner = InstrumentedAudioUnitRunner()
            let timeline = TimelineRecorder()
            runner.timeline = timeline

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { runner }
            )

            let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
            capture.onStreamEvent = { [weak capture] event in
                timeline.record(.stream(event))
                if case .willStop = event, stopOnNextWillStop.withLock({ let v = $0; $0 = false; return v }) {
                    capture?.stop()
                }
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            let configuresBefore = session.configureCallCount
            let startsBefore = runner.startCount

            stopOnNextWillStop.withLock { $0 = true }
            try capture.start(CaptureSettings(voiceProcessing: .on))

            XCTAssertEqual(capture.state, .off, "Direct start() must not reactivate or restart after reentrant stop() in .willStop")
            XCTAssertFalse(capture.isSessionWanted)
            XCTAssertEqual(session.configureCallCount, configuresBefore)
            XCTAssertEqual(runner.startCount, startsBefore)
            assertBalancedAndOrdered(timeline.entries)
        }

        // 5. `onFormatChange` calling reentrant stop().
        do {
            let session = StreamTestSessionController()
            session.currentSampleRate = 44_100
            let runner = InstrumentedAudioUnitRunner()
            let timeline = TimelineRecorder()
            runner.timeline = timeline

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { runner },
                restartPolicy: RestartPolicy(
                    maxRestartsInWindow: 5,
                    windowSeconds: 10.0,
                    initialDelaySeconds: 0.01,
                    silentStartTimeoutSeconds: 0.03
                )
            )
            capture.onStreamEvent = { timeline.record(.stream($0)) }
            capture.onFormatChange = { [weak capture] _ in
                capture?.stop()
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            XCTAssertEqual(capture.state, .off)
            XCTAssertFalse(capture.isSessionWanted)
            XCTAssertFalse(runner.isActive)

            Thread.sleep(forTimeInterval: 0.08)
            capture.flushQueueForTesting()
            XCTAssertEqual(capture.state, .off)
            XCTAssertEqual(runner.startCount, 1)
            assertBalancedAndOrdered(timeline.entries)
        }

        // 6. `retryNow()` (`attemptResumeLocked`) while unit is active in `.starting`.
        do {
            let session = StreamTestSessionController()
            let runner = InstrumentedAudioUnitRunner()
            let timeline = TimelineRecorder()
            runner.timeline = timeline

            let capture = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { runner }
            )

            let stopOnNextWillStop = OSAllocatedUnfairLock<Bool>(initialState: false)
            capture.onStreamEvent = { [weak capture] event in
                timeline.record(.stream(event))
                if case .willStop = event, stopOnNextWillStop.withLock({ let v = $0; $0 = false; return v }) {
                    capture?.stop()
                }
            }

            try capture.start(CaptureSettings(voiceProcessing: .off))
            XCTAssertEqual(capture.state, .starting)
            let configuresBefore = session.configureCallCount
            let startsBefore = runner.startCount

            stopOnNextWillStop.withLock { $0 = true }
            session.recordPermissionDenied = true
            capture.retryNow()
            capture.flushQueueForTesting()

            XCTAssertEqual(capture.state, .off, "attemptResumeLocked must not overwrite .off with .permissionDenied or reconfigure session")
            XCTAssertFalse(capture.isSessionWanted)
            XCTAssertEqual(session.configureCallCount, configuresBefore)
            XCTAssertEqual(runner.startCount, startsBefore)
            assertBalancedAndOrdered(timeline.entries)
        }
    }

    // 5e. AudioUnitRunner must require successful post-init format readback and reject
    //     stereo, unsupported layouts, and failed readback before emitting willStart, and must apply
    //     the validated read-back sample rate consistently to both CMicCaptureRT and StreamTiming.
    func testAudioUnitRunnerRejectsStereoUnsupportedLayoutAndFailedReadbackBeforeWillStart() throws {
        final class FakeCoreAudioUnitBackend: @unchecked Sendable {
            enum PostInitReadback {
                case format(AudioStreamBasicDescription)
                case error(OSStatus)
                case truncatedSize(UInt32, AudioStreamBasicDescription)
            }

            let lock = NSLock()
            var isInitialized = false
            var isRunning: UInt32 = 0
            var inputEnabled: UInt32 = 0
            var outputEnabled: UInt32 = 0
            var maxFrames: UInt32 = 4096
            var latencySeconds: Float64 = 0.005
            var configuredInputFormat = AudioStreamBasicDescription()
            var configuredOutputFormat = AudioStreamBasicDescription()
            var postInitReadback: PostInitReadback?
            var startCallCount = 0
            var stopCallCount = 0
            var disposeCallCount = 0

            func makeHooks() -> AudioUnitHooks {
                let fakeUnit = AudioUnit(bitPattern: 0x1000)!
                return AudioUnitHooks(
                    createComponentInstance: { _ in
                        self.lock.withLock {
                            self.isInitialized = false
                            self.isRunning = 0
                            self.inputEnabled = 0
                            self.outputEnabled = 0
                        }
                        return fakeUnit
                    },
                    setProperty: { _, id, scope, element, data, size in
                        self.lock.withLock {
                            switch (id, scope, element) {
                            case (kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1):
                                if size == UInt32(MemoryLayout<UInt32>.size) {
                                    self.inputEnabled = data.load(as: UInt32.self)
                                }
                            case (kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0):
                                if size == UInt32(MemoryLayout<UInt32>.size) {
                                    self.outputEnabled = data.load(as: UInt32.self)
                                }
                            case (kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1):
                                if size == UInt32(MemoryLayout<AudioStreamBasicDescription>.size) {
                                    self.configuredInputFormat = data.load(as: AudioStreamBasicDescription.self)
                                }
                            case (kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0):
                                if size == UInt32(MemoryLayout<AudioStreamBasicDescription>.size) {
                                    self.configuredOutputFormat = data.load(as: AudioStreamBasicDescription.self)
                                }
                            case (kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0):
                                if size == UInt32(MemoryLayout<UInt32>.size) {
                                    self.maxFrames = data.load(as: UInt32.self)
                                }
                            default:
                                break
                            }
                            return noErr
                        }
                    },
                    getProperty: { _, id, scope, element, data, sizePtr in
                        self.lock.withLock {
                            switch (id, scope, element) {
                            case (kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1):
                                data.storeBytes(of: self.inputEnabled, as: UInt32.self)
                                sizePtr.pointee = UInt32(MemoryLayout<UInt32>.size)
                                return noErr
                            case (kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0):
                                data.storeBytes(of: self.outputEnabled, as: UInt32.self)
                                sizePtr.pointee = UInt32(MemoryLayout<UInt32>.size)
                                return noErr
                            case (kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1):
                                if self.isInitialized, let override = self.postInitReadback {
                                    switch override {
                                    case .format(let asbd):
                                        data.storeBytes(of: asbd, as: AudioStreamBasicDescription.self)
                                        sizePtr.pointee = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                                        return noErr
                                    case .error(let status):
                                        return status
                                    case .truncatedSize(let truncated, let asbd):
                                        if truncated >= UInt32(MemoryLayout<AudioStreamBasicDescription>.size) {
                                            data.storeBytes(of: asbd, as: AudioStreamBasicDescription.self)
                                        }
                                        sizePtr.pointee = truncated
                                        return noErr
                                    }
                                }
                                data.storeBytes(of: self.configuredInputFormat, as: AudioStreamBasicDescription.self)
                                sizePtr.pointee = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                                return noErr
                            case (kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0):
                                data.storeBytes(of: self.configuredOutputFormat, as: AudioStreamBasicDescription.self)
                                sizePtr.pointee = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                                return noErr
                            case (kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0):
                                data.storeBytes(of: self.maxFrames, as: UInt32.self)
                                sizePtr.pointee = UInt32(MemoryLayout<UInt32>.size)
                                return noErr
                            case (kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0):
                                data.storeBytes(of: self.latencySeconds, as: Float64.self)
                                sizePtr.pointee = UInt32(MemoryLayout<Float64>.size)
                                return noErr
                            case (kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0):
                                data.storeBytes(of: self.isRunning, as: UInt32.self)
                                sizePtr.pointee = UInt32(MemoryLayout<UInt32>.size)
                                return noErr
                            default:
                                return noErr
                            }
                        }
                    },
                    initialize: { _ in
                        self.lock.withLock { self.isInitialized = true }
                        return noErr
                    },
                    uninitialize: { _ in
                        self.lock.withLock { self.isInitialized = false }
                        return noErr
                    },
                    start: { _ in
                        self.lock.withLock {
                            self.startCallCount += 1
                            self.isRunning = 1
                        }
                        return noErr
                    },
                    stop: { _ in
                        self.lock.withLock {
                            self.stopCallCount += 1
                            self.isRunning = 0
                        }
                        return noErr
                    },
                    dispose: { _ in
                        self.lock.withLock {
                            self.disposeCallCount += 1
                            self.isInitialized = false
                            self.isRunning = 0
                        }
                        return noErr
                    },
                    addPropertyListener: { _, _, _, _ in noErr },
                    removePropertyListener: { _, _, _, _ in noErr }
                )
            }
        }

        func monoInt16ASBD(sampleRate: Double) -> AudioStreamBasicDescription {
            AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
        }

        final class SinkProbe {
            let lock = NSLock()
            var deliveries: [(Double, Int32)] = []
        }

        let probeTrampoline: MicRTSinkTrampoline = { ctx, _, _, rate, ch, _ in
            let p = Unmanaged<SinkProbe>.fromOpaque(ctx).takeUnretainedValue()
            p.lock.withLock { p.deliveries.append((rate, ch)) }
        }

        let rejectedCases: [(label: String, readback: FakeCoreAudioUnitBackend.PostInitReadback)] = [
            (
                "stereo Int16",
                .format(AudioStreamBasicDescription(
                    mSampleRate: 48_000,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                    mBytesPerPacket: 4,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: 4,
                    mChannelsPerFrame: 2,
                    mBitsPerChannel: 16,
                    mReserved: 0
                ))
            ),
            ("failed StreamFormat readback", .error(kAudioUnitErr_InvalidPropertyValue)),
            ("truncated StreamFormat readback", .truncatedSize(16, monoInt16ASBD(sampleRate: 48_000))),
            (
                "Float32 mono",
                .format(AudioStreamBasicDescription(
                    mSampleRate: 48_000,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                    mBytesPerPacket: 4,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: 4,
                    mChannelsPerFrame: 1,
                    mBitsPerChannel: 32,
                    mReserved: 0
                ))
            ),
            (
                "big-endian Int16",
                .format(AudioStreamBasicDescription(
                    mSampleRate: 48_000,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsBigEndian,
                    mBytesPerPacket: 2,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: 2,
                    mChannelsPerFrame: 1,
                    mBitsPerChannel: 16,
                    mReserved: 0
                ))
            ),
            (
                "non-interleaved Int16",
                .format(AudioStreamBasicDescription(
                    mSampleRate: 48_000,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                    mBytesPerPacket: 2,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: 2,
                    mChannelsPerFrame: 1,
                    mBitsPerChannel: 16,
                    mReserved: 0
                ))
            ),
            (
                "24-bit PCM",
                .format(AudioStreamBasicDescription(
                    mSampleRate: 48_000,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                    mBytesPerPacket: 3,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: 3,
                    mChannelsPerFrame: 1,
                    mBitsPerChannel: 24,
                    mReserved: 0
                ))
            ),
            (
                "zero sample rate",
                .format(monoInt16ASBD(sampleRate: 0))
            ),
            (
                "non-LinearPCM formatID",
                .format(AudioStreamBasicDescription(
                    mSampleRate: 48_000,
                    mFormatID: kAudioFormatAppleLossless,
                    mFormatFlags: 0,
                    mBytesPerPacket: 2,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: 2,
                    mChannelsPerFrame: 1,
                    mBitsPerChannel: 16,
                    mReserved: 0
                ))
            ),
        ]

        for (label, readback) in rejectedCases {
            guard let rt = mic_rt_state_create(1024, probeTrampoline) else {
                XCTFail("Failed to allocate MicRTState")
                return
            }
            defer { mic_rt_state_destroy(rt) }

            let probe = SinkProbe()
            _ = mic_rt_replace_sink_context(rt, Unmanaged.passRetained(probe).toOpaque())
            defer {
                if let prev = mic_rt_replace_sink_context(rt, nil) {
                    Unmanaged<SinkProbe>.fromOpaque(prev).release()
                }
            }

            let backend = FakeCoreAudioUnitBackend()
            backend.postInitReadback = readback
            let runner = AudioUnitRunner(hooks: backend.makeHooks())

            var willStartCalled = false
            var willStopCalled = false

            XCTAssertThrowsError(
                try runner.start(
                    useVoiceProcessing: false,
                    sampleRate: 48_000,
                    rtState: rt,
                    onWillStart: { _, _, _ in
                        willStartCalled = true
                        return true
                    },
                    onWillStopBeforeCleanup: {
                        willStopCalled = true
                    }
                ),
                "AudioUnitRunner must reject \(label)"
            )
            XCTAssertFalse(willStartCalled, "Must reject \(label) before emitting willStart")
            XCTAssertFalse(willStopCalled, "Must not emit willStop when willStart was never emitted for \(label)")
            XCTAssertEqual(backend.lock.withLock { backend.startCallCount }, 0, "AudioOutputUnitStart must not be called for \(label)")
            XCTAssertFalse(runner.isActive, "Runner must not remain active after rejecting \(label)")

            // Verify C runtime never accepted multichannel metadata.
            var samples = [Int16](repeating: 100, count: 64)
            samples.withUnsafeMutableBufferPointer { buf in
                mic_rt_process_samples(rt, buf.baseAddress!, 64, 1, 1_000_000)
            }
            let deliveries = probe.lock.withLock { probe.deliveries }
            XCTAssertEqual(deliveries.last?.1, 1, "Runtime channel count must remain mono (1) after rejecting \(label)")
        }

        // Valid negotiated mono Int16 at a slightly different sample rate (within 0.5 Hz of requested)
        // AND at a different nominal rate (44.1 kHz) must be applied consistently to BOTH runtime and StreamTiming.
        for negotiatedRate in [48_000.25, 44_100.0] {
            guard let rt = mic_rt_state_create(1024, probeTrampoline) else {
                XCTFail("Failed to allocate MicRTState")
                return
            }
            defer { mic_rt_state_destroy(rt) }

            let probe = SinkProbe()
            _ = mic_rt_replace_sink_context(rt, Unmanaged.passRetained(probe).toOpaque())
            defer {
                if let prev = mic_rt_replace_sink_context(rt, nil) {
                    Unmanaged<SinkProbe>.fromOpaque(prev).release()
                }
            }

            let backend = FakeCoreAudioUnitBackend()
            backend.postInitReadback = .format(monoInt16ASBD(sampleRate: negotiatedRate))
            let runner = AudioUnitRunner(hooks: backend.makeHooks())

            var willStartFormat: PCMFormat?
            let outcome = try runner.start(
                useVoiceProcessing: false,
                sampleRate: 48_000.0,
                rtState: rt,
                onWillStart: { format, _, _ in
                    willStartFormat = format
                    return true
                },
                onWillStopBeforeCleanup: {}
            )

            guard case .started(let result) = outcome else {
                XCTFail("Expected valid mono Int16 at \(negotiatedRate) Hz to start")
                return
            }
            let expectedFormat = PCMFormat(sampleRate: negotiatedRate, channels: 1)
            XCTAssertEqual(willStartFormat, expectedFormat)
            XCTAssertEqual(result.format, expectedFormat)

            var samples = [Int16](repeating: 250, count: 64)
            samples.withUnsafeMutableBufferPointer { buf in
                mic_rt_process_samples(rt, buf.baseAddress!, 64, 1, 1_000_000)
            }
            let deliveries = probe.lock.withLock { probe.deliveries }
            XCTAssertEqual(deliveries.count, 1)
            XCTAssertEqual(deliveries[0].0, negotiatedRate, accuracy: 1e-9, "CMicCaptureRT sampleRate must match validated StreamTiming rate")
            XCTAssertEqual(deliveries[0].1, 1)

            runner.stop(rtState: rt)
        }
    }

    // 5f. end-to-end recovery: Rejected stereo & failed readback during route rebuild
    //     are clean start failures that recovery retries without stray stream events until valid mono arrives.
    func testRecoveryHandlesRejectedStereoAndFailedReadbackAndRecoversOnValidMono() throws {
        enum QueuedFormat {
            case format(AudioStreamBasicDescription)
            case error(OSStatus)
        }

        func monoInt16ASBD(sampleRate: Double) -> AudioStreamBasicDescription {
            AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
        }

        let stereo44k = AudioStreamBasicDescription(
            mSampleRate: 44_100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        final class SequencedAudioUnitBackend: @unchecked Sendable {
            let lock = NSLock()
            var queue: [QueuedFormat]
            var currentPostInit: QueuedFormat?
            var isInitialized = false
            var isRunning: UInt32 = 0
            var inputEnabled: UInt32 = 0
            var outputEnabled: UInt32 = 0
            var maxFrames: UInt32 = 4096
            var configuredInputFormat = AudioStreamBasicDescription()
            var initializeCount = 0
            var startCount = 0

            init(queue: [QueuedFormat]) {
                self.queue = queue
            }

            func makeHooks() -> AudioUnitHooks {
                let fakeUnit = AudioUnit(bitPattern: 0x2000)!
                return AudioUnitHooks(
                    createComponentInstance: { _ in
                        self.lock.withLock {
                            self.isInitialized = false
                            self.isRunning = 0
                            self.currentPostInit = self.queue.isEmpty ? nil : self.queue.removeFirst()
                        }
                        return fakeUnit
                    },
                    setProperty: { _, id, scope, element, data, size in
                        self.lock.withLock {
                            switch (id, scope, element) {
                            case (kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1):
                                if size == UInt32(MemoryLayout<UInt32>.size) { self.inputEnabled = data.load(as: UInt32.self) }
                            case (kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0):
                                if size == UInt32(MemoryLayout<UInt32>.size) { self.outputEnabled = data.load(as: UInt32.self) }
                            case (kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1):
                                if size == UInt32(MemoryLayout<AudioStreamBasicDescription>.size) {
                                    self.configuredInputFormat = data.load(as: AudioStreamBasicDescription.self)
                                }
                            case (kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0):
                                if size == UInt32(MemoryLayout<UInt32>.size) { self.maxFrames = data.load(as: UInt32.self) }
                            default:
                                break
                            }
                            return noErr
                        }
                    },
                    getProperty: { _, id, scope, element, data, sizePtr in
                        self.lock.withLock {
                            switch (id, scope, element) {
                            case (kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1):
                                data.storeBytes(of: self.inputEnabled, as: UInt32.self)
                                sizePtr.pointee = UInt32(MemoryLayout<UInt32>.size)
                                return noErr
                            case (kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0):
                                data.storeBytes(of: self.outputEnabled, as: UInt32.self)
                                sizePtr.pointee = UInt32(MemoryLayout<UInt32>.size)
                                return noErr
                            case (kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1):
                                if self.isInitialized, let spec = self.currentPostInit {
                                    switch spec {
                                    case .format(let asbd):
                                        data.storeBytes(of: asbd, as: AudioStreamBasicDescription.self)
                                        sizePtr.pointee = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                                        return noErr
                                    case .error(let status):
                                        return status
                                    }
                                }
                                data.storeBytes(of: self.configuredInputFormat, as: AudioStreamBasicDescription.self)
                                sizePtr.pointee = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                                return noErr
                            case (kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0):
                                data.storeBytes(of: self.maxFrames, as: UInt32.self)
                                sizePtr.pointee = UInt32(MemoryLayout<UInt32>.size)
                                return noErr
                            case (kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0):
                                data.storeBytes(of: Float64(0.003), as: Float64.self)
                                sizePtr.pointee = UInt32(MemoryLayout<Float64>.size)
                                return noErr
                            case (kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0):
                                data.storeBytes(of: self.isRunning, as: UInt32.self)
                                sizePtr.pointee = UInt32(MemoryLayout<UInt32>.size)
                                return noErr
                            default:
                                return noErr
                            }
                        }
                    },
                    initialize: { _ in
                        self.lock.withLock {
                            self.isInitialized = true
                            self.initializeCount += 1
                        }
                        return noErr
                    },
                    uninitialize: { _ in
                        self.lock.withLock { self.isInitialized = false }
                        return noErr
                    },
                    start: { _ in
                        self.lock.withLock {
                            self.startCount += 1
                            self.isRunning = 1
                        }
                        return noErr
                    },
                    stop: { _ in
                        self.lock.withLock { self.isRunning = 0 }
                        return noErr
                    },
                    dispose: { _ in
                        self.lock.withLock {
                            self.isInitialized = false
                            self.isRunning = 0
                        }
                        return noErr
                    },
                    addPropertyListener: { _, _, _, _ in noErr },
                    removePropertyListener: { _, _, _, _ in noErr }
                )
            }
        }

        let clock = StreamTestClock(startNs: 200_000_000_000)
        let session = StreamTestSessionController()
        let backend = SequencedAudioUnitBackend(queue: [
            .format(monoInt16ASBD(sampleRate: 48_000)),
            .format(stereo44k),
            .error(kAudioUnitErr_InvalidPropertyValue),
            .format(monoInt16ASBD(sampleRate: 44_100)),
        ])
        let runner = AudioUnitRunner(hooks: backend.makeHooks())

        let capture = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(
                maxRestartsInWindow: 10,
                windowSeconds: 10.0,
                initialDelaySeconds: 0.01,
                silentStartTimeoutSeconds: 1.0
            )
        )
        capture.setDebugManualTimersForTesting(true)

        let events = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        capture.onStreamEvent = { event in
            events.withLock { $0.append(event) }
        }

        var live = [Int16](repeating: 300, count: 480)
        try capture.start(CaptureSettings(voiceProcessing: .off))
        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)

        // Trigger route rebuild to 44.1 kHz: attempt 1 returns stereo, attempt 2 fails readback,
        // attempt 3 returns valid 44.1 kHz mono Int16.
        session.currentSampleRate = 44_100
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()

        for _ in 0..<5 {
            if backend.lock.withLock({ backend.startCount >= 2 && backend.isRunning == 1 }) {
                break
            }
            clock.advance(seconds: 0.05)
            XCTAssertTrue(capture.firePendingRestartForTesting(), "Expected scheduled recovery retry")
        }
        capture.flushQueueForTesting()

        XCTAssertTrue(runner.isActive, "Recovery must succeed once valid mono Int16 readback arrives")
        XCTAssertEqual(backend.lock.withLock { backend.initializeCount }, 4, "Should have attempted 1 initial + 2 rejected + 1 recovered init")
        XCTAssertEqual(backend.lock.withLock { backend.startCount }, 2, "Only valid mono units may reach AudioOutputUnitStart")

        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()

        XCTAssertEqual(capture.state, .running)
        XCTAssertEqual(capture.format, PCMFormat(sampleRate: 44_100, channels: 1))
        XCTAssertEqual(capture.timing.format, PCMFormat(sampleRate: 44_100, channels: 1))
        XCTAssertEqual(capture.successfulRecoveryCount, 1)

        capture.stop()
        let recorded = events.withLock { $0 }
        // Exactly 2 pairs: initial 48 kHz mono and recovered 44.1 kHz mono (zero events for rejected attempts).
        XCTAssertEqual(recorded.count, 4, "Rejected stereo and failed-readback attempts must not emit willStart/willStop")
        if recorded.count == 4 {
            if case .willStart(let t0, onDevice: true) = recorded[0] {
                XCTAssertEqual(t0.format, PCMFormat(sampleRate: 48_000, channels: 1))
            } else {
                XCTFail("Expected initial willStart, got \(recorded[0])")
            }
            XCTAssertEqual(recorded[1], .willStop)
            if case .willStart(let t1, onDevice: true) = recorded[2] {
                XCTAssertEqual(t1.format, PCMFormat(sampleRate: 44_100, channels: 1))
            } else {
                XCTFail("Expected recovered 44.1 kHz mono willStart, got \(recorded[2])")
            }
            XCTAssertEqual(recorded[3], .willStop)
        }
    }

    // 5g. A rate change whose first start fails (`stoppedImmediatelyAfterStart`) must not
    //     commit the provisional format or suppress `onFormatChange` when the subsequent retry succeeds.
    func testFormatChangeNotificationFiresAfterRateChangeImmediateStopRecovery() throws {
        let clock = StreamTestClock(startNs: 220_000_000_000)
        let session = StreamTestSessionController()
        let runner = InstrumentedAudioUnitRunner()
        let timeline = TimelineRecorder()
        runner.timeline = timeline

        let capture = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: { runner },
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(
                maxRestartsInWindow: 10,
                windowSeconds: 10.0,
                initialDelaySeconds: 0.01,
                silentStartTimeoutSeconds: 1.0
            )
        )
        capture.setDebugManualTimersForTesting(true)

        let formatChanges = OSAllocatedUnfairLock<[PCMFormat]>(initialState: [])
        let observedTimingInWillStart = OSAllocatedUnfairLock<[StreamTiming]>(initialState: [])
        capture.onFormatChange = { format in
            formatChanges.withLock { $0.append(format) }
        }
        capture.onStreamEvent = { [weak capture] event in
            timeline.record(.stream(event))
            if case .willStart(let timing, _) = event, let capture {
                XCTAssertEqual(capture.timing, timing)
                observedTimingInWillStart.withLock { $0.append(timing) }
            }
        }

        var live = [Int16](repeating: 300, count: 480)
        try capture.start(CaptureSettings(voiceProcessing: .off))
        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        XCTAssertEqual(capture.format, PCMFormat(sampleRate: 48_000, channels: 1))
        XCTAssertTrue(formatChanges.withLock { $0.isEmpty })

        // Rate changes to 44.1 kHz, first unit stops immediately after start, retry succeeds at 44.1 kHz.
        runner.enqueueErrors([AudioUnitRunnerError.stoppedImmediatelyAfterStart])
        session.currentSampleRate = 44_100
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()

        // Immediately after the failed 44.1 kHz start (before backoff retry fires), committed format
        // must still reflect the last successfully started 48 kHz unit and onFormatChange has not fired.
        XCTAssertEqual(capture.state, .recovering)
        XCTAssertEqual(capture.format, PCMFormat(sampleRate: 48_000, channels: 1))
        XCTAssertTrue(formatChanges.withLock { $0.isEmpty })

        clock.advance(seconds: 0.02)
        XCTAssertTrue(capture.firePendingRestartForTesting())
        capture.flushQueueForTesting()

        XCTAssertTrue(runner.isActive, "Backoff retry should succeed at 44.1 kHz")
        XCTAssertGreaterThanOrEqual(runner.startCount, 3)
        clock.advance(seconds: 0.01)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()

        XCTAssertEqual(capture.state, .running)
        XCTAssertEqual(capture.format, PCMFormat(sampleRate: 44_100, channels: 1))
        XCTAssertEqual(capture.timing.format, PCMFormat(sampleRate: 44_100, channels: 1))
        XCTAssertEqual(
            formatChanges.withLock { $0 },
            [PCMFormat(sampleRate: 44_100, channels: 1)],
            "onFormatChange must fire when 44.1 kHz succeeds after a failed 44.1 kHz immediate-stop attempt"
        )

        // Failed 48 kHz start followed by reverting to 44.1 kHz before retry must NOT emit a spurious format change.
        clock.advance(seconds: 11.0)
        capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
        capture.runWatchdogTickForTesting()

        let startsBeforeRevert = runner.startCount
        runner.enqueueErrors([AudioUnitRunnerError.stoppedImmediatelyAfterStart])
        session.currentSampleRate = 48_000
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()
        // Immediately revert session sample rate back to 44.1 kHz before retry fires.
        session.currentSampleRate = 44_100

        clock.advance(seconds: 0.02)
        XCTAssertTrue(capture.firePendingRestartForTesting())
        capture.flushQueueForTesting()

        XCTAssertTrue(runner.isActive)
        XCTAssertGreaterThanOrEqual(runner.startCount, startsBeforeRevert + 2)
        XCTAssertEqual(capture.format, PCMFormat(sampleRate: 44_100, channels: 1))
        XCTAssertEqual(
            formatChanges.withLock { $0 },
            [PCMFormat(sampleRate: 44_100, channels: 1)],
            "Reverting to the last successfully started rate after a failed attempt must not emit a duplicate format change"
        )

        capture.stop()
        assertBalancedAndOrdered(timeline.entries)
    }

    // 6. Balanced and ordered stream events across interruptions, route changes, buffer resizing,
    //    stall/silent-start/immediate-stop recovery, background refusal, media reset, stop, and deinit.
    func testStreamEventsBalancedAndOrderedAcrossAllLifecycleAndRecoveryPaths() throws {
        let clock = StreamTestClock(startNs: 50_000_000_000)
        let session = StreamTestSessionController()
        let bgTasks = StreamTestBackgroundTasks()
        let timeline = TimelineRecorder()

        var runners: [InstrumentedAudioUnitRunner] = []
        let capture = MicrophoneCapture(
            sessionFactory: { session },
            runnerFactory: {
                let r = InstrumentedAudioUnitRunner()
                r.timeline = timeline
                r.setUnitLatencyProvider { $0 ? 0.015 : 0.002 }
                runners.append(r)
                return r
            },
            backgroundTaskController: bgTasks,
            nowNsProvider: { clock.nowNs },
            restartPolicy: RestartPolicy(
                maxRestartsInWindow: 20,
                windowSeconds: 10.0,
                initialDelaySeconds: 0.01,
                silentStartTimeoutSeconds: 0.08
            ),
            initialAppActive: true,
            installSystemObservers: false,
            missingInputDebounceSeconds: 0,
            interruptionRetryIntervalSeconds: 0.03
        )
        capture.setDebugManualTimersForTesting(true)
        capture.onStreamEvent = { timeline.record(.stream($0)) }

        var live = [Int16](repeating: 400, count: 480)
        func deliverFreshCallback() {
            clock.advance(seconds: 0.010)
            capture.injectCallbackForTesting(samples: &live, nowNs: clock.nowNs)
            capture.runWatchdogTickForTesting()
        }

        // A. Pre-willStart initialize failure emits zero stream events.
        runners[0].enqueueErrors([AudioUnitRunnerError.osStatus(step: "initialize", status: -10868)])
        XCTAssertThrowsError(try capture.start(CaptureSettings(voiceProcessing: .off)))
        XCTAssertTrue(timeline.entries.isEmpty, "Pre-init failure must not emit willStart/willStop")

        // B. Initial start -> running.
        try capture.start(CaptureSettings(voiceProcessing: .off))
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)

        // C. Interruption began & ended.
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .interrupted("Another app or call"))

        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)

        // D. Route sample-rate + buffer + latency change.
        session.currentSampleRate = 44_100
        session.currentIOBufferDurationSeconds = 256.0 / 44_100.0
        session.currentInputLatencySeconds = 0.009
        capture.handleRouteChangeEvent(reason: .routeConfigurationChange)
        capture.flushQueueForTesting()
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)
        XCTAssertEqual(
            capture.timing,
            StreamTiming(PCMFormat(sampleRate: 44_100, channels: 1), buffer: 256.0 / 44_100.0, latency: 0.011)
        )

        // E. Route input loss -> input restored.
        session.isInputAvailable = false
        capture.handleRouteChangeEvent(reason: .oldDeviceUnavailable)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .noInputAvailable)

        session.isInputAvailable = true
        session.currentSampleRate = 48_000
        session.currentIOBufferDurationSeconds = 480.0 / 48_000.0
        session.currentInputLatencySeconds = 0.004
        capture.handleRouteChangeEvent(reason: .newDeviceAvailable)
        capture.flushQueueForTesting()
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)

        // F. Buffer resizing via oversized RT slice rejection.
        let oversized = AudioUnitRunner.maxFramesPerSlice + 1024
        capture.injectRenderErrorForTesting(
            status: kAudioUnitErr_TooManyFramesToProcess,
            rejectedFrames: oversized,
            nowNs: clock.nowNs
        )
        capture.runWatchdogTickForTesting()
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)

        // G. Buffer resizing via MaximumFramesPerSlice property listener.
        capture.handleMaxFramesPerSliceChanged(oversized + 1024)
        capture.flushQueueForTesting()
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)

        // H. Stall recovery (backoff -> replacement unit). Advance clock past rolling window so backoff starts fresh.
        clock.advance(seconds: 11.0)
        deliverFreshCallback()
        clock.advance(seconds: 1.5)
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .recovering)
        clock.advance(seconds: 0.02)
        XCTAssertTrue(capture.firePendingRestartForTesting())
        XCTAssertTrue(runners[0].isActive, "Stall recovery should restart the unit after backoff")
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)

        // I. Post-willStart failure (`stoppedImmediatelyAfterStart`) -> balanced willStart/willStop + retry.
        clock.advance(seconds: 11.0)
        deliverFreshCallback()
        runners[0].enqueueErrors([AudioUnitRunnerError.stoppedImmediatelyAfterStart])
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()
        clock.advance(seconds: 0.02)
        XCTAssertTrue(capture.firePendingRestartForTesting())
        XCTAssertTrue(runners[0].isActive, "Recovery after stoppedImmediatelyAfterStart should restart the unit")
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)

        // I2. Silent-start recovery (unit starts, delivers zero callbacks past silentStartTimeoutSeconds -> restarts).
        clock.advance(seconds: 11.0)
        deliverFreshCallback()
        let startsBeforeSilent = runners[0].startCount
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()
        XCTAssertEqual(runners[0].startCount, startsBeforeSilent + 1)
        // Fire silent-start check with zero callbacks, then fire scheduled backoff retry.
        clock.advance(seconds: 0.10)
        XCTAssertTrue(capture.fireSilentStartForTesting())
        clock.advance(seconds: 0.02)
        XCTAssertTrue(capture.firePendingRestartForTesting())
        XCTAssertGreaterThanOrEqual(runners[0].startCount, startsBeforeSilent + 2, "Silent start must trigger restart")
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)

        // J. Background recording refusal -> foreground resume.
        capture.handleAppActiveChangedEvent(false)
        capture.handleInterruptionEvent(type: .began, reason: .default)
        capture.flushQueueForTesting()
        session.configureError = NSError(
            domain: NSOSStatusErrorDomain,
            code: AVAudioSession.ErrorCode.cannotStartRecording.rawValue
        )
        capture.handleInterruptionEvent(type: .ended, reason: nil, shouldResume: true)
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .needsForeground)

        session.configureError = nil
        capture.handleAppActiveChangedEvent(true)
        capture.flushQueueForTesting()
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)

        // K. Media services reset -> willStop before abandon -> explicit user Start.
        capture.handleMediaServicesResetEvent()
        capture.flushQueueForTesting()
        XCTAssertEqual(capture.state, .needsUserStart)
        XCTAssertEqual(runners[0].abandonCount, 1)

        try capture.start(CaptureSettings(voiceProcessing: .on))
        deliverFreshCallback()
        XCTAssertEqual(capture.state, .running)
        XCTAssertEqual(
            capture.timing,
            StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 480.0 / 48_000.0, latency: 0.004 + 0.015)
        )
        XCTAssertEqual(capture.timing.latencySeconds, 0.019, accuracy: 1e-12)

        // L. Stop (and redundant second Stop must not emit duplicate willStop).
        capture.stop()
        capture.stop()

        assertBalancedAndOrdered(timeline.entries)
        XCTAssertGreaterThanOrEqual(timeline.streamEvents.count, 20)

        // M. Releasing a running capture without calling stop() emits final willStop in deinit.
        let deinitTimeline = TimelineRecorder()
        let deinitRunner = InstrumentedAudioUnitRunner()
        deinitRunner.timeline = deinitTimeline
        do {
            let scoped = MicrophoneCapture(
                sessionFactory: { session },
                runnerFactory: { deinitRunner }
            )
            scoped.onStreamEvent = { deinitTimeline.record(.stream($0)) }
            try scoped.start(CaptureSettings(voiceProcessing: .off))
        }
        assertBalancedAndOrdered(deinitTimeline.entries)
        XCTAssertEqual(deinitTimeline.streamEvents.count, 2)
    }

    // 7. Simulator 440 Hz tone: frequency, timing, StreamEvent ordering, mute, levelDBFS,
    //    2,000 live replaceSink replacements, and clean stop without microphone permission.
    #if DEBUG && targetEnvironment(simulator)
    func testSimulatorTone440HzWaveformTimingMuteAndQuiescence() throws {
        let capture = MicrophoneCapture.makeSimulatorToneForTesting()
        capture.setDebugManualTimersForTesting(true)
        let events = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        let firstCallbackSawWillStart = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        capture.onStreamEvent = { event in
            events.withLock { $0.append(event) }
        }

        let collected = OSAllocatedUnfairLock<(samples: [Int16], formats: [PCMFormat], frameCounts: [Int], hostTimes: [UInt64])>(
            initialState: ([], [], [], [])
        )
        let targetCallbacks = 30
        let gotToneExp = expectation(description: "Received 30 simulator tone callbacks (~300 ms)")
        let fulfilledTone = OSAllocatedUnfairLock<Bool>(initialState: false)

        capture.replaceSink { ptr, frames, format, hostTime in
            firstCallbackSawWillStart.withLock { seen in
                if seen == nil {
                    seen = events.withLock { !$0.isEmpty }
                }
            }
            let buf = UnsafeBufferPointer(start: ptr, count: frames)
            let countNow: Int = collected.withLock { state in
                state.samples.append(contentsOf: buf)
                state.formats.append(format)
                state.frameCounts.append(frames)
                state.hostTimes.append(hostTime)
                return state.frameCounts.count
            }
            if countNow >= targetCallbacks {
                let shouldFulfill = fulfilledTone.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldFulfill {
                    gotToneExp.fulfill()
                }
            }
        }

        try capture.start(CaptureSettings(voiceProcessing: .off))

        let expectedTiming = StreamTiming(
            PCMFormat(sampleRate: 48_000, channels: 1),
            buffer: 0.010,
            latency: 0.0
        )
        XCTAssertEqual(capture.timing, expectedTiming)
        XCTAssertEqual(capture.currentInputDescription, "Simulator Tone (440 Hz)")

        wait(for: [gotToneExp], timeout: 15.0)

        // Watchdog should have promoted capture to `.running` based on real tone callbacks.
        capture.runWatchdogTickForTesting()
        XCTAssertEqual(capture.state, .running)
        XCTAssertEqual(firstCallbackSawWillStart.withLock { $0 }, true, "willStart must arrive before first tone callback")

        let data = collected.withLock { $0 }
        XCTAssertTrue(data.formats.allSatisfy { $0 == PCMFormat(sampleRate: 48_000, channels: 1) })
        XCTAssertTrue(data.frameCounts.allSatisfy { $0 == 480 })
        XCTAssertTrue(data.hostTimes.allSatisfy { $0 > 0 })
        // Host times must be monotonically non-decreasing.
        for i in 1..<data.hostTimes.count {
            XCTAssertGreaterThanOrEqual(data.hostTimes[i], data.hostTimes[i - 1])
        }

        // Verify exact 440 Hz tone via DFT power ratio and zero-crossing frequency.
        let samples = Array(data.samples.prefix(480 * 25)) // 12,000 samples = 0.25 s = 110 exact cycles of 440 Hz
        let power440 = dftMagnitude(samples: samples, sampleRate: 48_000, frequencyHz: 440.0)
        let power350 = dftMagnitude(samples: samples, sampleRate: 48_000, frequencyHz: 350.0)
        let power550 = dftMagnitude(samples: samples, sampleRate: 48_000, frequencyHz: 550.0)
        let power880 = dftMagnitude(samples: samples, sampleRate: 48_000, frequencyHz: 880.0)

        XCTAssertGreaterThan(power440, power350 * 50.0, "440 Hz tone must dominate 350 Hz")
        XCTAssertGreaterThan(power440, power550 * 50.0, "440 Hz tone must dominate 550 Hz")
        XCTAssertGreaterThan(power440, power880 * 50.0, "440 Hz tone must dominate 2nd harmonic 880 Hz")

        var risingCrossings = 0
        for i in 1..<samples.count {
            if samples[i - 1] <= 0 && samples[i] > 0 {
                risingCrossings += 1
            }
        }
        let durationSeconds = Double(samples.count) / 48_000.0
        let estimatedHz = Double(risingCrossings) / durationSeconds
        XCTAssertEqual(estimatedHz, 440.0, accuracy: 4.0)

        // Pre-mute RMS level for peak 8192 is ~ -15.05 dBFS.
        XCTAssertEqual(capture.levelDBFS, -15.05, accuracy: 1.0)

        // Verify mute zeroes sink output while preserving pre-mute levelDBFS.
        let mutedSamplesExp = expectation(description: "Received muted zeroed tone callback")
        let fulfilledMuted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let sawAllZeroMuted = OSAllocatedUnfairLock<Bool>(initialState: false)
        capture.muted = true
        capture.replaceSink { ptr, frames, _, _ in
            let buf = UnsafeBufferPointer(start: ptr, count: frames)
            if buf.allSatisfy({ $0 == 0 }) {
                sawAllZeroMuted.withLock { $0 = true }
                let shouldFulfill = fulfilledMuted.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldFulfill {
                    mutedSamplesExp.fulfill()
                }
            }
        }
        wait(for: [mutedSamplesExp], timeout: 15.0)
        XCTAssertTrue(sawAllZeroMuted.withLock { $0 })
        XCTAssertEqual(capture.levelDBFS, -15.05, accuracy: 1.0, "Pre-mute level must stay intact while muted")
        capture.muted = false

        // Stress 2,000 sink replacements under the live SimulatorToneRunner timer callbacks!
        let postRetireCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        var prior: SinkToken?
        for i in 0..<2_000 {
            if i % 10 == 0 {
                capture.replaceSink(nil)
                if let p = prior {
                    p.markRetired()
                    if p.violations > 0 { postRetireCalls.withLock { $0 += p.violations } }
                    prior = nil
                }
            } else {
                let token = SinkToken()
                capture.replaceSink { [token] _, _, _, _ in
                    token.withActiveCall()
                    if token.violations > 0 { postRetireCalls.withLock { $0 += 1 } }
                }
                if let p = prior {
                    p.markRetired()
                    if p.violations > 0 { postRetireCalls.withLock { $0 += p.violations } }
                }
                prior = token
            }
        }
        capture.replaceSink(nil)
        if let p = prior {
            p.markRetired()
            XCTAssertEqual(p.violations, 0)
        }
        XCTAssertEqual(postRetireCalls.withLock { $0 }, 0)

        // Stop and verify zero trailing callbacks and balanced StreamEvents.
        let trailingCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        capture.replaceSink { _, _, _, _ in
            trailingCalls.withLock { $0 += 1 }
        }
        capture.stop()
        let countAfterStop = trailingCalls.withLock { $0 }
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(trailingCalls.withLock { $0 }, countAfterStop, "No callbacks may fire after stop()")
        XCTAssertEqual(capture.state, .off)
        XCTAssertEqual(events.withLock { $0 }, [
            .willStart(expectedTiming, onDevice: false),
            .willStop,
        ])
    }
    #endif

    // 8. Build flag check: when compiled with -DMICLINK_SIMULATOR_TONE, default MicrophoneCapture()
    //    uses the 440 Hz tone source directly without ever requesting microphone permission.
    func testSimulatorToneBuildFlagBehavior() throws {
        #if MICLINK_SIMULATOR_TONE
        XCTAssertTrue(MicrophoneCapture.isSimulatorToneEnabled)

        let capture = MicrophoneCapture()
        #if DEBUG
        capture.setDebugManualTimersForTesting(true)
        #endif
        capture.setAppActive(true)
        XCTAssertEqual(capture.currentInputDescription, "Simulator Tone (440 Hz)")

        let events = OSAllocatedUnfairLock<[StreamEvent]>(initialState: [])
        capture.onStreamEvent = { event in
            events.withLock { $0.append(event) }
        }

        let gotCallback = expectation(description: "Default MicrophoneCapture() delivers 440 Hz tone under build flag")
        let fulfilled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let collected = OSAllocatedUnfairLock<[Int16]>(initialState: [])
        capture.replaceSink { ptr, frames, _, _ in
            let buf = UnsafeBufferPointer(start: ptr, count: frames)
            let total: Int = collected.withLock { arr in
                arr.append(contentsOf: buf)
                return arr.count
            }
            if total >= 480 * 10 {
                let shouldFulfill = fulfilled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldFulfill {
                    gotCallback.fulfill()
                }
            }
        }

        try capture.start(CaptureSettings(voiceProcessing: .off))
        wait(for: [gotCallback], timeout: 15.0)

        let samples = Array(collected.withLock { $0 }.prefix(480 * 10))
        let power440 = dftMagnitude(samples: samples, sampleRate: 48_000, frequencyHz: 440.0)
        let power700 = dftMagnitude(samples: samples, sampleRate: 48_000, frequencyHz: 700.0)
        XCTAssertGreaterThan(power440, power700 * 20.0)

        capture.stop()
        XCTAssertEqual(events.withLock { $0 }, [
            .willStart(StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.010, latency: 0.0), onDevice: false),
            .willStop,
        ])
        #else
        XCTAssertFalse(MicrophoneCapture.isSimulatorToneEnabled)
        #endif
    }

    private func dftMagnitude(samples: [Int16], sampleRate: Double, frequencyHz: Double) -> Double {
        let omega = (2.0 * Double.pi * frequencyHz) / sampleRate
        var real = 0.0
        var imag = 0.0
        for (n, sample) in samples.enumerated() {
            let x = Double(sample) / 32_768.0
            let angle = omega * Double(n)
            real += x * cos(angle)
            imag -= x * sin(angle)
        }
        return hypot(real, imag) / Double(max(1, samples.count))
    }
}
