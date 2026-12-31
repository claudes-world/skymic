// SPDX-License-Identifier: MIT AND Apache-2.0

import AVFoundation
import CMicCaptureRT
import Foundation
import MicLinkCore
import os
import UIKit

// Real-time iPad microphone capture using raw Core Audio units (VoiceProcessingIO / RemoteIO).
// Adapted from:
// - Sill (https://github.com/Saffsanity/sill, iOSClient/AudioOutput.swift,
//   Copyright 2026 Noah Saffer, licensed under the Apache License, Version 2.0):
//   keeping AVAudioSession active across unit restarts, 2-second silent-start detection,
//   and media services reset rebuild.
// - Remote Microphone (https://github.com/wherexml/remote-microphone,
//   Copyright (c) 2026 Remote Microphone contributors, licensed under the MIT License):
//   generation counter guarding stale asynchronous audio callbacks.
// Changed for SkyMic: rewritten around a C real-time capture layer (CMicCaptureRT),
// quiescent sink replacement, bounded background-task recovery, and sanitized state events.
// See LICENSE, LICENSES/Apache-2.0.txt, NOTICE, and THIRD-PARTY.md.

private final class SinkBox {
    let sink: CaptureSink
    init(_ sink: @escaping CaptureSink) {
        self.sink = sink
    }
}

private let swiftSinkTrampoline: MicRTSinkTrampoline = { context, samples, frameCount, sampleRate, channels, hostTime in
    let box = Unmanaged<SinkBox>.fromOpaque(context).takeUnretainedValue()
    let format = PCMFormat(sampleRate: sampleRate, channels: Int(channels))
    box.sink(samples, Int(frameCount), format, hostTime)
}

public enum MicrophoneCaptureError: LocalizedError, Equatable {
    case foregroundRequired
    case permissionDenied
    case noInputAvailable
    case realTimeAllocationFailed

    public var errorDescription: String? {
        switch self {
        case .foregroundRequired:
            return "Open SkyMic to start the microphone."
        case .permissionDenied:
            return "Microphone permission is denied. Allow access in Settings."
        case .noInputAvailable:
            return "No microphone input is available."
        case .realTimeAllocationFailed:
            return "Unable to allocate audio capture buffer."
        }
    }
}

public struct BackgroundIntervalRTMetrics: Equatable, Sendable {
    public let epoch: UInt64
    public let enteredNs: UInt64
    public let callbackCount: UInt64
    public let lastCallbackNs: UInt64?
    public let renderedAudioSeconds: Double
    public let mutedAudioSeconds: Double
    public let longestGapSeconds: Double
    public let gapsOverOneSecond: UInt64
    public let exactZeroUnmutedSeconds: Double
    public let longestExactZeroRunSeconds: Double
    public let exactZeroRunsOverOneSecond: UInt64

    public init(
        epoch: UInt64,
        enteredNs: UInt64,
        callbackCount: UInt64,
        lastCallbackNs: UInt64?,
        renderedAudioSeconds: Double,
        mutedAudioSeconds: Double = 0,
        longestGapSeconds: Double,
        gapsOverOneSecond: UInt64,
        exactZeroUnmutedSeconds: Double,
        longestExactZeroRunSeconds: Double,
        exactZeroRunsOverOneSecond: UInt64
    ) {
        self.epoch = epoch
        self.enteredNs = enteredNs
        self.callbackCount = callbackCount
        self.lastCallbackNs = lastCallbackNs
        self.renderedAudioSeconds = renderedAudioSeconds
        self.mutedAudioSeconds = mutedAudioSeconds
        self.longestGapSeconds = longestGapSeconds
        self.gapsOverOneSecond = gapsOverOneSecond
        self.exactZeroUnmutedSeconds = exactZeroUnmutedSeconds
        self.longestExactZeroRunSeconds = longestExactZeroRunSeconds
        self.exactZeroRunsOverOneSecond = exactZeroRunsOverOneSecond
    }
}

public struct CaptureMetricsSnapshot: Equatable, Sendable {
    public let callbackCount: UInt64
    public let firstCallbackNs: UInt64?
    public let lastCallbackNs: UInt64?
    public let nowNs: UInt64
    public let sessionStartNs: UInt64?
    public let startupLatencySeconds: Double?
    public let timeSinceLastCallbackSeconds: Double?
    public let longestGapSeconds: Double
    public let gapsOverOneSecond: UInt64
    public let lastGapSeconds: Double?
    public let renderedAudioSeconds: Double
    public let mutedAudioSeconds: Double
    public let renderErrorCount: UInt64
    public let lastRenderError: Int32?
    public let lastRenderErrorNs: UInt64?
    public let oversizedBufferCount: UInt64
    public let lastRejectedFrameCount: UInt32?
    public let bufferCapacityFrames: UInt32
    public let silentOutputCallbackCount: UInt64
    public let callbackSizeSpread: CallbackSizeSpread
    public let silentInput: SilentInputStatistics
    public let backgroundIntervalRT: BackgroundIntervalRTMetrics?

    public init(
        callbackCount: UInt64,
        firstCallbackNs: UInt64?,
        lastCallbackNs: UInt64?,
        nowNs: UInt64,
        sessionStartNs: UInt64?,
        startupLatencySeconds: Double?,
        timeSinceLastCallbackSeconds: Double?,
        longestGapSeconds: Double,
        gapsOverOneSecond: UInt64,
        lastGapSeconds: Double?,
        renderedAudioSeconds: Double,
        mutedAudioSeconds: Double = 0,
        renderErrorCount: UInt64,
        lastRenderError: Int32?,
        lastRenderErrorNs: UInt64?,
        oversizedBufferCount: UInt64,
        lastRejectedFrameCount: UInt32?,
        bufferCapacityFrames: UInt32,
        silentOutputCallbackCount: UInt64,
        callbackSizeSpread: CallbackSizeSpread,
        silentInput: SilentInputStatistics,
        backgroundIntervalRT: BackgroundIntervalRTMetrics?
    ) {
        self.callbackCount = callbackCount
        self.firstCallbackNs = firstCallbackNs
        self.lastCallbackNs = lastCallbackNs
        self.nowNs = nowNs
        self.sessionStartNs = sessionStartNs
        self.startupLatencySeconds = startupLatencySeconds
        self.timeSinceLastCallbackSeconds = timeSinceLastCallbackSeconds
        self.longestGapSeconds = longestGapSeconds
        self.gapsOverOneSecond = gapsOverOneSecond
        self.lastGapSeconds = lastGapSeconds
        self.renderedAudioSeconds = renderedAudioSeconds
        self.mutedAudioSeconds = mutedAudioSeconds
        self.renderErrorCount = renderErrorCount
        self.lastRenderError = lastRenderError
        self.lastRenderErrorNs = lastRenderErrorNs
        self.oversizedBufferCount = oversizedBufferCount
        self.lastRejectedFrameCount = lastRejectedFrameCount
        self.bufferCapacityFrames = bufferCapacityFrames
        self.silentOutputCallbackCount = silentOutputCallbackCount
        self.callbackSizeSpread = callbackSizeSpread
        self.silentInput = silentInput
        self.backgroundIntervalRT = backgroundIntervalRT
    }
}

public final class MicrophoneCapture: AudioCaptureStream, @unchecked Sendable {
    private static let defaultInputRecheckCount = 3
    private static let defaultInputRecheckDelaySeconds: Double = 0.03
    private static let defaultMissingInputDebounceSeconds: Double = 0.25
    private static let defaultMissingInputRetryDelays: [Double] = [0.5, 1.0, 2.0, 4.0]
    private static let oneSecondNs: UInt64 = 1_000_000_000

    private let queue = DispatchQueue(label: "do.claude.skymic.capture", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let sessionFactory: () -> AudioSessionControlling
    private let runnerFactory: () -> AudioUnitRunning
    private let backgroundTaskController: BackgroundTaskControlling
    private let nowNsProvider: () -> UInt64
    private let installSystemObservers: Bool
    private let shouldInstallAudioSessionObservers: Bool

    private let inputRecheckCount: Int
    private let inputRecheckDelaySeconds: Double
    private let missingInputDebounceSeconds: Double
    private let missingInputRetryDelays: [Double]
    private let interruptionRetryIntervalSeconds: Double

    private var sessionController: AudioSessionControlling
    private var runner: AudioUnitRunning
    private let rtState: MicRTStateRef

    // Thread-safe atomic epochs checked without blocking on `queue` so Stop immediately
    // invalidates any in-flight activation or delayed MainActor callback.
    private let cancelEpochLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let stateDeliveryEpochLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    // `_format` tracks the last successfully started PCMFormat (committed only after unit startup
    // succeeds, and used for `onFormatChange` comparisons). `_timing` carries the provisional
    // `StreamTiming` published to `.willStart`.
    private var _format = PCMFormat(sampleRate: 48_000, channels: 1)
    private var _timing = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.010, latency: 0.0)
    private var _streamStarted = false
    private var _state: CaptureState = .off
    private var _settings = CaptureSettings()
    private var _voiceProcessingActive = false
    private var _audioUnitDiagnostics: AudioUnitDiagnostics?
    private var _categoryGuardCount = 0
    private var _categoryRepairSuccessCount = 0
    private var _categoryRepairFailureCount = 0
    private var _categoryRepairSuppressedCount = 0
    private var _lastCategoryRepairError: String?
    private var _mediaResetCount = 0
    private var _lastActivationError: String?
    private var _latestSessionSnapshot: AudioSessionSnapshot?
    private var _wanted = false
    private var _isAppActive = true
    private var _isShutDown = false
    private var _backgroundRefusalLatched = false

    private var _sessionStartNs: UInt64?
    private var _finalizedAtNs: UInt64?
    private var _bgActiveEpoch: UInt64 = 0
    private var _bgEnteredNs: UInt64 = 0
    private var _bgExitedNs: UInt64?
    private var _lastObservedOversizedBufferCount: UInt64 = 0

    private var generation: UInt64 = 0
    private var unitGeneration: UInt64 = 0
    private var callbackCountAtUnitStart: UInt64 = 0
    private var silentOutputCallbackCountAtUnitStart: UInt64 = 0
    private var unitStartedNs: UInt64 = 0
    private var currentUnitIsReplacement = false
    private var restartPolicy: RestartPolicy

    private var pendingRestartWork: DispatchWorkItem?
    private var silentStartWork: DispatchWorkItem?
    private var missingInputDebounceWork: DispatchWorkItem?
    private var missingInputRetryWork: DispatchWorkItem?
    private var missingInputRetryAttempt: Int = 0
    private var resumeInputRecheckWork: DispatchWorkItem?
    private var backgroundTaskFallbackWork: DispatchWorkItem?
    private var backgroundTransitionToken: UInt64 = 0
    private var pendingBackgroundStopToken: UInt64?
    private var pendingBackgroundAction: (@Sendable () -> Void)?
    private var pendingBackgroundActionRunsWithoutGrant = false
    private var interruptionRetryTimer: DispatchSourceTimer?
    private var watchdogTimer: DispatchSourceTimer?
    private var watchdogTick: UInt64 = 0
    #if DEBUG
    private var debugManualTimers: Bool = false
    private var debugInterruptionRetryAction: (() -> Void)?
    #endif

    private let sinkLock = NSLock()
    private var currentSinkBox: Unmanaged<SinkBox>?
    private var _sink: CaptureSink?
    private var _onState: (@MainActor @Sendable (CaptureState) -> Void)?
    private var _onFormatChange: (@Sendable (PCMFormat) -> Void)?
    private var _onStreamEvent: (@Sendable (StreamEvent) -> Void)?
    private var _onInterruption: (@MainActor @Sendable (InterruptionEvent) -> Void)?
    private var _onInterruptionOnset: (@Sendable (UInt64) -> Void)?
    private var _onCaptureRecovered: (@Sendable (UInt64) -> Void)?
    private var interruptionGeneration: UInt64 = 0
    private var _onSessionSnapshot: (@MainActor @Sendable (AudioSessionSnapshot) -> Void)?
    private var _onNeedsForeground: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)?
    private var _onNeedsUserStart: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)?

    private var sessionObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []

    /// `true` only in Debug iOS Simulator builds compiled with `-DMICLINK_SIMULATOR_TONE`.
    public static var isSimulatorToneEnabled: Bool {
        #if MICLINK_SIMULATOR_TONE
        #if !DEBUG
        #error("MICLINK_SIMULATOR_TONE is allowed in DEBUG builds only and cannot be compiled into a release build.")
        #endif
        #if !targetEnvironment(simulator)
        #error("MICLINK_SIMULATOR_TONE is allowed on iOS Simulator builds only.")
        #endif
        return true
        #else
        return false
        #endif
    }

    public convenience init() {
        let active: Bool
        if Thread.isMainThread {
            active = UIApplication.shared.applicationState == .active
        } else {
            active = DispatchQueue.main.sync {
                UIApplication.shared.applicationState == .active
            }
        }
        #if MICLINK_SIMULATOR_TONE
        self.init(
            sessionFactory: { SimulatorToneSessionController() },
            runnerFactory: { SimulatorToneRunner() },
            backgroundTaskController: NoOpBackgroundTaskController(),
            nowNsProvider: { mic_rt_continuous_now_ns() },
            restartPolicy: RestartPolicy(),
            initialAppActive: active,
            installSystemObservers: true,
            installAudioSessionObservers: false
        )
        #else
        self.init(
            sessionFactory: { AudioSessionController() },
            runnerFactory: { AudioUnitRunner() },
            backgroundTaskController: UIApplicationBackgroundTaskController(),
            nowNsProvider: { mic_rt_continuous_now_ns() },
            restartPolicy: RestartPolicy(),
            initialAppActive: active,
            installSystemObservers: true,
            installAudioSessionObservers: true
        )
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Selects between the continuous 440 Hz tone and the uniquely spaced distinct-chirp sequence
    /// used to measure steady-state capture-to-output added delay on the common host monotonic clock.
    public static func setSimulatorSignalMode(_ mode: SimulatorSignalMode) {
        SimulatorSignalControl.shared.setMode(mode)
    }

    public static var simulatorSignalMode: SimulatorSignalMode {
        SimulatorSignalControl.shared.mode
    }

    public static func setSimulatorJitterBurstBlocks(_ blocks: Int) {
        SimulatorSignalControl.shared.setJitterBurstBlocks(blocks)
    }

    public static var simulatorJitterBurstBlocks: Int {
        SimulatorSignalControl.shared.jitterBurstBlocks
    }

    public static func simulatorChirpEvents() -> [SimulatorChirpEvent] {
        SimulatorSignalControl.shared.eventsSnapshot()
    }

    public static var simulatorDroppedChirpEvents: UInt64 {
        SimulatorSignalControl.shared.droppedEvents
    }

    public static func resetSimulatorChirpEvents() {
        SimulatorSignalControl.shared.resetEvents()
    }

    /// Debug Simulator factory for testing the 440 Hz tone pipeline directly without requiring
    /// `-DMICLINK_SIMULATOR_TONE` at build time.
    static func makeSimulatorToneForTesting(
        sampleRate: Double = SimulatorToneSessionController.defaultSampleRate,
        framesPerCallback: Int = SimulatorToneRunner.defaultFramesPerCallback,
        inputLatencySeconds: Double = 0.0,
        nowNsProvider: @escaping () -> UInt64 = { mic_rt_continuous_now_ns() },
        initialAppActive: Bool = true
    ) -> MicrophoneCapture {
        let ioBuffer = Double(framesPerCallback) / sampleRate
        return MicrophoneCapture(
            sessionFactory: {
                SimulatorToneSessionController(
                    sampleRate: sampleRate,
                    ioBufferDurationSeconds: ioBuffer,
                    inputLatencySeconds: inputLatencySeconds
                )
            },
            runnerFactory: {
                SimulatorToneRunner(framesPerCallback: framesPerCallback)
            },
            backgroundTaskController: NoOpBackgroundTaskController(),
            nowNsProvider: nowNsProvider,
            restartPolicy: RestartPolicy(),
            initialAppActive: initialAppActive,
            installSystemObservers: false,
            installAudioSessionObservers: false
        )
    }
    #endif

    init(
        sessionFactory: @escaping () -> AudioSessionControlling,
        runnerFactory: @escaping () -> AudioUnitRunning,
        backgroundTaskController: BackgroundTaskControlling? = nil,
        nowNsProvider: @escaping () -> UInt64 = { mic_rt_continuous_now_ns() },
        restartPolicy: RestartPolicy = RestartPolicy(),
        initialAppActive: Bool = true,
        installSystemObservers: Bool = false,
        installAudioSessionObservers: Bool? = nil,
        inputRecheckCount: Int = MicrophoneCapture.defaultInputRecheckCount,
        inputRecheckDelaySeconds: Double = MicrophoneCapture.defaultInputRecheckDelaySeconds,
        missingInputDebounceSeconds: Double = MicrophoneCapture.defaultMissingInputDebounceSeconds,
        missingInputRetryDelays: [Double] = MicrophoneCapture.defaultMissingInputRetryDelays,
        interruptionRetryIntervalSeconds: Double = RestartPolicy.defaultInterruptionRetryIntervalSeconds
    ) {
        guard let rt = mic_rt_state_create(AudioUnitRunner.maxFramesPerSlice, swiftSinkTrampoline) else {
            fatalError("Failed to allocate MicRTState")
        }
        self.rtState = rt
        self.sessionFactory = sessionFactory
        self.runnerFactory = runnerFactory
        self.backgroundTaskController = backgroundTaskController
            ?? (installSystemObservers ? UIApplicationBackgroundTaskController() : NoOpBackgroundTaskController())
        self.nowNsProvider = nowNsProvider
        self.sessionController = sessionFactory()
        self.runner = runnerFactory()
        self.restartPolicy = restartPolicy
        self._isAppActive = initialAppActive
        self.installSystemObservers = installSystemObservers
        self.shouldInstallAudioSessionObservers = installAudioSessionObservers ?? installSystemObservers
        self.inputRecheckCount = max(0, inputRecheckCount)
        self.inputRecheckDelaySeconds = max(0, inputRecheckDelaySeconds)
        self.missingInputDebounceSeconds = max(0, missingInputDebounceSeconds)
        self.missingInputRetryDelays = missingInputRetryDelays
        self.interruptionRetryIntervalSeconds = max(0.01, interruptionRetryIntervalSeconds)
        self._timing = StreamTiming(
            self._format,
            buffer: self.sessionController.currentIOBufferDurationSeconds,
            latency: self.sessionController.currentInputLatencySeconds
        )

        queue.setSpecific(key: queueKey, value: 1)
        wireRunnerCallbacks(self.runner)

        if installSystemObservers {
            installAppObservers()
        }
        if self.shouldInstallAudioSessionObservers {
            self.installAudioSessionObservers()
        }
    }

    deinit {
        removeAudioSessionObservers()
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        appObservers.removeAll()

        bumpCancelEpoch()
        performOnQueueSync {
            teardownEverythingLocked(deactivateSession: false)
        }
        replaceSink(nil)
        mic_rt_state_destroy(rtState)
    }

    /// Explicit synchronous teardown safe to call before releasing the owner.
    public func shutdown() {
        let stopBoundaryNs = nowNs()
        removeAudioSessionObservers()
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        appObservers.removeAll()
        bumpCancelEpoch()
        performOnQueueSync {
            _isShutDown = true
            teardownEverythingLocked(deactivateSession: true)
            guard !_wanted else { return }
            finalizeMetricsLocked(at: stopBoundaryNs)
            transitionStateLocked(.off)
        }
    }

    // MARK: - AudioCapture / AudioCaptureStream contract

    public var format: PCMFormat {
        performOnQueueSync { _format }
    }

    public var timing: StreamTiming {
        performOnQueueSync { _timing }
    }

    public var state: CaptureState {
        performOnQueueSync { _state }
    }

    public var onState: (@MainActor @Sendable (CaptureState) -> Void)? {
        get { performOnQueueSync { _onState } }
        set { performOnQueueSync { _onState = newValue } }
    }

    public var onFormatChange: (@Sendable (PCMFormat) -> Void)? {
        get { performOnQueueSync { _onFormatChange } }
        set { performOnQueueSync { _onFormatChange = newValue } }
    }

    public var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
        get { performOnQueueSync { _onStreamEvent } }
        set { performOnQueueSync { _onStreamEvent = newValue } }
    }

    public var sink: CaptureSink? {
        get { sinkLock.withLock { _sink } }
        set { replaceSink(newValue) }
    }

    public func replaceSink(_ sink: CaptureSink?) {
        let oldBox: Unmanaged<SinkBox>? = sinkLock.withLock {
            _sink = sink
            let newBox = sink.map { Unmanaged.passRetained(SinkBox($0)) }
            let prevPtr = mic_rt_replace_sink_context(rtState, newBox?.toOpaque())
            currentSinkBox = newBox
            return prevPtr.map { Unmanaged<SinkBox>.fromOpaque($0) }
        }
        oldBox?.release()
    }

    public var muted: Bool {
        get { mic_rt_is_muted(rtState) }
        set { mic_rt_set_muted(rtState, newValue) }
    }

    public var levelDBFS: Float {
        mic_rt_level_dbfs(rtState)
    }

    public var categoryGuardCount: Int {
        performOnQueueSync { _categoryGuardCount }
    }

    // MARK: - Diagnostics accessors

    public var onInterruption: (@MainActor @Sendable (InterruptionEvent) -> Void)? {
        get { performOnQueueSync { _onInterruption } }
        set { performOnQueueSync { _onInterruption = newValue } }
    }

    /// Invoked on the capture control queue (never on the audio render thread and never dropped by
    /// MainActor state-delivery coalescing) at the onset of every audio interruption, including
    /// `.builtInMicMuted` / `.microphoneCoveredOrMuted` and media services reset, carrying the
    /// monotonic capture interruption generation.
    public var onInterruptionOnset: (@Sendable (UInt64) -> Void)? {
        get { performOnQueueSync { _onInterruptionOnset } }
        set { performOnQueueSync { _onInterruptionOnset = newValue } }
    }

    /// Invoked on the capture control queue when capture authoritatively transitions to `.running`,
    /// carrying the current `interruptionGeneration` so the runner can clear a stuck external
    /// interruption latch without an `.ended` notification while rejecting stale callbacks.
    public var onCaptureRecovered: (@Sendable (UInt64) -> Void)? {
        get { performOnQueueSync { _onCaptureRecovered } }
        set { performOnQueueSync { _onCaptureRecovered = newValue } }
    }

    public var onSessionSnapshot: (@MainActor @Sendable (AudioSessionSnapshot) -> Void)? {
        get { performOnQueueSync { _onSessionSnapshot } }
        set { performOnQueueSync { _onSessionSnapshot = newValue } }
    }

    public var onNeedsForeground: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)? {
        get { performOnQueueSync { _onNeedsForeground } }
        set { performOnQueueSync { _onNeedsForeground = newValue } }
    }

    public var onNeedsUserStart: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)? {
        get { performOnQueueSync { _onNeedsUserStart } }
        set { performOnQueueSync { _onNeedsUserStart = newValue } }
    }

    public var voiceProcessingActive: Bool {
        performOnQueueSync { _voiceProcessingActive }
    }

    public var voiceProcessingSilentOutputRender: Bool? {
        performOnQueueSync {
            guard let diag = _audioUnitDiagnostics, diag.useVoiceProcessing else { return nil }
            return diag.silentOutputConfigured
        }
    }

    public var audioUnitDiagnostics: AudioUnitDiagnostics? {
        performOnQueueSync {
            guard var diag = _audioUnitDiagnostics else { return nil }
            let totalSilent = mic_rt_snapshot(rtState).silentOutputCallbackCount
            diag.silentOutputCallbackCount = totalSilent >= silentOutputCallbackCountAtUnitStart
                ? (totalSilent - silentOutputCallbackCountAtUnitStart)
                : 0
            diag.sessionSilentOutputCallbackCount = totalSilent
            return diag
        }
    }

    public var restartCount: Int {
        performOnQueueSync { restartPolicy.actualUnitRestarts }
    }

    public var scheduledRetryCount: Int {
        performOnQueueSync { restartPolicy.scheduledRetries }
    }

    public var cancelledRetryCount: Int {
        performOnQueueSync { restartPolicy.cancelledRetries }
    }

    public var successfulRecoveryCount: Int {
        performOnQueueSync { restartPolicy.successfulRecoveries }
    }

    public var mediaResetCount: Int {
        performOnQueueSync { _mediaResetCount }
    }

    public var categoryRepairSuccessCount: Int {
        performOnQueueSync { _categoryRepairSuccessCount }
    }

    public var categoryRepairFailureCount: Int {
        performOnQueueSync { _categoryRepairFailureCount }
    }

    public var categoryRepairSuppressedCount: Int {
        performOnQueueSync { _categoryRepairSuppressedCount }
    }

    public var lastCategoryRepairError: String? {
        performOnQueueSync { _lastCategoryRepairError }
    }

    public var preferredInputGuardSuppressedCount: Int {
        performOnQueueSync { sessionController.preferredInputSuppressedCount }
    }

    public var lastActivationError: String? {
        performOnQueueSync { _lastActivationError }
    }

    public var latestSessionSnapshot: AudioSessionSnapshot? {
        performOnQueueSync { _latestSessionSnapshot }
    }

    public var isSessionWanted: Bool {
        performOnQueueSync { _wanted }
    }

    public var isBackgroundRefusalLatched: Bool {
        performOnQueueSync { _backgroundRefusalLatched }
    }

    public var currentInputDescription: String {
        performOnQueueSync { sessionController.currentInputDescription }
    }

    public var isOtherAudioPlaying: Bool {
        performOnQueueSync { sessionController.isOtherAudioPlaying }
    }

    public func currentMonotonicNs() -> UInt64 {
        nowNs()
    }

    public func metricsSnapshot() -> CaptureMetricsSnapshot {
        performOnQueueSync {
            buildMetricsSnapshotLocked()
        }
    }

    /// Marks background entry for lock-free per-interval tracking in `CMicCaptureRT`.
    public func markDidEnterBackground(at monotonicNs: UInt64? = nil) {
        performOnQueueSync {
            guard _wanted else { return }
            let ts = monotonicNs ?? nowNs()
            _bgEnteredNs = ts
            _bgExitedNs = nil
            mic_rt_set_background_active(rtState, true, ts)
            _bgActiveEpoch = mic_rt_snapshot(rtState).bgActiveEpoch
        }
    }

    /// Marks return to foreground for lock-free per-interval tracking in `CMicCaptureRT`.
    public func markWillEnterForeground(at monotonicNs: UInt64? = nil) {
        performOnQueueSync {
            let ts = monotonicNs ?? nowNs()
            if _bgActiveEpoch != 0 && _bgExitedNs == nil {
                _bgExitedNs = ts
            }
            mic_rt_set_background_active(rtState, false, ts)
        }
    }

    /// Synchronizes app active state (useful when UIKit active state changes before NotificationCenter delivery).
    public func setAppActive(_ active: Bool) {
        performOnQueueSync {
            _isAppActive = active
        }
    }

    private func buildMetricsSnapshotLocked() -> CaptureMetricsSnapshot {
        let snap = mic_rt_snapshot(rtState)
        let evalNs = _finalizedAtNs ?? nowNs()

        var buckets: [CallbackSizeBucket] = []
        let bucketCount = Int(min(snap.bucketCount, UInt32(MIC_RT_FRAME_SIZE_SLOTS)))
        withUnsafePointer(to: snap.bucketFrames) { framesPtr in
            withUnsafePointer(to: snap.bucketSampleRates) { ratesPtr in
                withUnsafePointer(to: snap.bucketCounts) { countsPtr in
                    framesPtr.withMemoryRebound(to: UInt32.self, capacity: Int(MIC_RT_FRAME_SIZE_SLOTS)) { fBuf in
                        ratesPtr.withMemoryRebound(to: UInt32.self, capacity: Int(MIC_RT_FRAME_SIZE_SLOTS)) { rBuf in
                            countsPtr.withMemoryRebound(to: UInt64.self, capacity: Int(MIC_RT_FRAME_SIZE_SLOTS)) { cBuf in
                                for i in 0..<bucketCount {
                                    let frames = fBuf[i]
                                    let rateHz = rBuf[i]
                                    let count = cBuf[i]
                                    if frames > 0 && count > 0 {
                                        buckets.append(CallbackSizeBucket(frames: frames, sampleRateHz: rateHz, count: count))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let spread = CallbackSizeSpread(
            minFrames: snap.minFrameCount,
            maxFrames: snap.maxFrameCount,
            lastFrames: snap.lastFrameCount,
            totalFrames: snap.totalFrames,
            callbackCount: snap.callbackCount,
            buckets: buckets,
            overflowCount: snap.overflowFrameSizeCount
        )

        let silentInput = SilentInputStatistics(
            exactZeroCallbacks: snap.exactZeroUnmutedCallbacks,
            totalExactZeroSeconds: Double(snap.totalExactZeroUnmutedNs) / 1_000_000_000.0,
            currentExactZeroRunSeconds: Double(snap.currentExactZeroUnmutedRunNs) / 1_000_000_000.0,
            longestExactZeroRunSeconds: Double(snap.longestExactZeroUnmutedRunNs) / 1_000_000_000.0,
            runsOverOneSecond: snap.exactZeroRunsOver1sCount
        )

        let firstCbNs: UInt64? = (snap.callbackCount > 0 && snap.firstCallbackNs > 0) ? snap.firstCallbackNs : nil
        let lastCbNs: UInt64? = (snap.callbackCount > 0 && snap.lastCallbackNs > 0) ? snap.lastCallbackNs : nil

        let startupLatencySec: Double?
        if let first = firstCbNs, let startNs = _sessionStartNs, first >= startNs {
            startupLatencySec = Double(first - startNs) / 1_000_000_000.0
        } else {
            startupLatencySec = nil
        }

        // Include any outstanding gap since last successful callback without double-counting.
        let outstandingGapNs: UInt64
        let timeSinceLastSec: Double?
        if let last = lastCbNs, evalNs >= last {
            outstandingGapNs = evalNs - last
            timeSinceLastSec = Double(outstandingGapNs) / 1_000_000_000.0
        } else {
            outstandingGapNs = 0
            timeSinceLastSec = nil
        }

        let effectiveLongestGapNs = max(snap.longestGapNs, outstandingGapNs)
        let effectiveGapsOver1s = snap.gapsOver1sCount + (outstandingGapNs > Self.oneSecondNs ? 1 : 0)

        let bgMetrics: BackgroundIntervalRTMetrics?
        if _bgActiveEpoch != 0 {
            let bgEvalNs = _bgExitedNs ?? evalNs
            if snap.bgStatsEpoch == _bgActiveEpoch {
                let bgOutstandingNs: UInt64
                if snap.bgLastCallbackNs > 0 && bgEvalNs >= snap.bgLastCallbackNs {
                    bgOutstandingNs = bgEvalNs - snap.bgLastCallbackNs
                } else {
                    bgOutstandingNs = 0
                }
                let bgLongest = max(snap.bgLongestGapNs, bgOutstandingNs)
                let bgGapsOver1s = snap.bgGapsOver1sCount + (bgOutstandingNs > Self.oneSecondNs ? 1 : 0)
                bgMetrics = BackgroundIntervalRTMetrics(
                    epoch: _bgActiveEpoch,
                    enteredNs: _bgEnteredNs,
                    callbackCount: snap.bgCallbackCount,
                    lastCallbackNs: snap.bgLastCallbackNs > 0 ? snap.bgLastCallbackNs : nil,
                    renderedAudioSeconds: Double(snap.bgRenderedAudioNs) / 1_000_000_000.0,
                    mutedAudioSeconds: Double(snap.bgMutedAudioNs) / 1_000_000_000.0,
                    longestGapSeconds: Double(bgLongest) / 1_000_000_000.0,
                    gapsOverOneSecond: bgGapsOver1s,
                    exactZeroUnmutedSeconds: Double(snap.bgTotalExactZeroUnmutedNs) / 1_000_000_000.0,
                    longestExactZeroRunSeconds: Double(snap.bgLongestExactZeroUnmutedRunNs) / 1_000_000_000.0,
                    exactZeroRunsOverOneSecond: snap.bgExactZeroRunsOver1sCount
                )
            } else {
                // Zero callbacks have arrived during this background interval so far.
                let bgOutageNs = bgEvalNs >= _bgEnteredNs ? (bgEvalNs - _bgEnteredNs) : 0
                bgMetrics = BackgroundIntervalRTMetrics(
                    epoch: _bgActiveEpoch,
                    enteredNs: _bgEnteredNs,
                    callbackCount: 0,
                    lastCallbackNs: nil,
                    renderedAudioSeconds: 0,
                    mutedAudioSeconds: 0,
                    longestGapSeconds: Double(bgOutageNs) / 1_000_000_000.0,
                    gapsOverOneSecond: bgOutageNs > Self.oneSecondNs ? 1 : 0,
                    exactZeroUnmutedSeconds: 0,
                    longestExactZeroRunSeconds: 0,
                    exactZeroRunsOverOneSecond: 0
                )
            }
        } else {
            bgMetrics = nil
        }

        return CaptureMetricsSnapshot(
            callbackCount: snap.callbackCount,
            firstCallbackNs: firstCbNs,
            lastCallbackNs: lastCbNs,
            nowNs: evalNs,
            sessionStartNs: _sessionStartNs,
            startupLatencySeconds: startupLatencySec,
            timeSinceLastCallbackSeconds: timeSinceLastSec,
            longestGapSeconds: Double(effectiveLongestGapNs) / 1_000_000_000.0,
            gapsOverOneSecond: effectiveGapsOver1s,
            lastGapSeconds: snap.callbackCount >= 2 ? Double(snap.lastGapNs) / 1_000_000_000.0 : nil,
            renderedAudioSeconds: Double(snap.renderedAudioNs) / 1_000_000_000.0,
            mutedAudioSeconds: Double(snap.mutedAudioNs) / 1_000_000_000.0,
            renderErrorCount: snap.renderErrorCount,
            lastRenderError: snap.renderErrorCount > 0 ? Int32(snap.lastRenderError) : nil,
            lastRenderErrorNs: snap.renderErrorCount > 0 && snap.lastRenderErrorNs > 0 ? snap.lastRenderErrorNs : nil,
            oversizedBufferCount: snap.oversizedBufferCount,
            lastRejectedFrameCount: snap.oversizedBufferCount > 0 ? snap.lastRejectedFrameCount : nil,
            bufferCapacityFrames: snap.bufferCapacityFrames,
            silentOutputCallbackCount: snap.silentOutputCallbackCount,
            callbackSizeSpread: spread,
            silentInput: silentInput,
            backgroundIntervalRT: bgMetrics
        )
    }

    // MARK: - Control API

    public func start(_ settings: CaptureSettings) throws {
        try performOnQueueSync {
            // Reserve `.needsForeground` strictly for an existing wanted session.
            guard _isAppActive else {
                throw MicrophoneCaptureError.foregroundRequired
            }

            if sessionController.recordPermissionDenied {
                _wanted = false
                _backgroundRefusalLatched = false
                transitionStateLocked(.permissionDenied)
                throw MicrophoneCaptureError.permissionDenied
            }

            let expectedCancel = bumpCancelEpoch()
            cancelPendingBackgroundTransitionLocked()
            cancelTimersLocked(countPendingRetryAsCancelled: false)
            stopUnitLocked()
            guard isCancelEpochCurrent(expectedCancel) else { return }
            mic_rt_reset_stats(rtState)
            restartPolicy.resetAll()
            _categoryGuardCount = 0
            _categoryRepairSuccessCount = 0
            _categoryRepairFailureCount = 0
            _categoryRepairSuppressedCount = 0
            _lastCategoryRepairError = nil
            _mediaResetCount = 0
            _lastActivationError = nil
            _audioUnitDiagnostics = nil
            _backgroundRefusalLatched = false
            _sessionStartNs = nowNs()
            _finalizedAtNs = nil
            _bgActiveEpoch = 0
            _bgEnteredNs = 0
            _bgExitedNs = nil
            _lastObservedOversizedBufferCount = 0
            silentOutputCallbackCountAtUnitStart = 0
            currentUnitIsReplacement = false
            _settings = settings
            _wanted = true
            generation &+= 1
            transitionStateLocked(.starting)

            do {
                // Configure and activate BEFORE checking input availability so the
                // recording route exists when inspected, with a short bounded recheck if settling.
                let nowSec = nowSeconds()
                let configured = try sessionController.configure(settings: settings, activate: true, now: nowSec)
                if !isCancelEpochCurrent(expectedCancel) || !_wanted {
                    if _wanted {
                        sessionController.deactivate()
                    }
                    return
                }

                recordSessionSnapshotLocked(trigger: "Activation", expectedCancel: expectedCancel)

                var inputReady = sessionController.isInputAvailable
                if !inputReady && inputRecheckCount > 0 {
                    for _ in 0..<inputRecheckCount {
                        guard isCancelEpochCurrent(expectedCancel), _wanted else {
                            if _wanted {
                                sessionController.deactivate()
                            }
                            return
                        }
                        if inputRecheckDelaySeconds > 0 {
                            Thread.sleep(forTimeInterval: inputRecheckDelaySeconds)
                        }
                        if sessionController.isInputAvailable {
                            inputReady = true
                            break
                        }
                    }
                }

                guard isCancelEpochCurrent(expectedCancel), _wanted else {
                    if _wanted {
                        sessionController.deactivate()
                    }
                    return
                }

                if !inputReady {
                    _wanted = false
                    _finalizedAtNs = nowNs()
                    cancelTimersLocked(countPendingRetryAsCancelled: false)
                    sessionController.deactivate()
                    transitionStateLocked(.noInputAvailable)
                    throw MicrophoneCaptureError.noInputAvailable
                }

                _voiceProcessingActive = configured.voiceProcessingActive
                startWatchdogLocked()
                try startUnitLocked(
                    sampleRate: configured.sampleRate,
                    isReplacementUnit: false,
                    allowImmediateRetry: true,
                    expectedCancel: expectedCancel
                )
            } catch let captureError as MicrophoneCaptureError {
                throw captureError
            } catch {
                if !isCancelEpochCurrent(expectedCancel) {
                    if _wanted {
                        let epochBeforeStop = currentCancelEpoch()
                        stopUnitLocked()
                        if isCancelEpochCurrent(epochBeforeStop) {
                            sessionController.deactivate()
                        }
                    }
                    return
                }
                _lastActivationError = AudioSessionController.describeError(error)
                _wanted = false
                cancelTimersLocked(countPendingRetryAsCancelled: false)
                stopUnitLocked()
                guard isCancelEpochCurrent(expectedCancel), !_wanted else { return }
                sessionController.deactivate()
                _finalizedAtNs = nowNs()
                transitionStateLocked(.hardwareFailure(AudioSessionController.describeError(error)))
                throw error
            }
        }
    }

    public func apply(_ settings: CaptureSettings) {
        queue.async { [weak self] in
            guard let self else { return }
            let previous = self._settings
            self._settings = settings
            guard self._wanted else { return }

            let newVP = settings.voiceProcessing.isEnabled
            let needsRebuild = newVP != self._voiceProcessingActive || previous.bluetoothMic != settings.bluetoothMic
            guard needsRebuild else { return }

            switch self._state {
            case .running, .starting, .recovering, .microphoneCoveredOrMuted:
                if self.runner.isActive {
                    self.reconfigureAndRestartUnitLocked(
                        keepSessionActive: true,
                        trigger: "Settings changed",
                        consumeRestartBudget: false,
                        expectedCancel: self.currentCancelEpoch()
                    )
                }
            default:
                break
            }
        }
    }

    public func retryNow() {
        queue.async { [weak self] in
            guard let self, self._wanted else { return }
            if self._isAppActive {
                self._backgroundRefusalLatched = false
                self.restartPolicy.resetWindow()
            }
            self.attemptResumeLocked(
                trigger: "Resume (Retry)",
                consumeRestartBudget: false,
                expectedCancel: self.currentCancelEpoch()
            )
        }
    }

    /// Cancels every pending retry, timer, and in-flight activation immediately.
    /// Records the monotonic Stop boundary before teardown, stops the unit, reads frozen counters,
    /// and clamps the boundary to at least the last successful callback timestamp so teardown/deactivation
    /// latency can never manufacture a failing gap.
    public func stop() {
        let stopBoundaryNs = nowNs()
        bumpCancelEpoch()
        performOnQueueSync {
            teardownEverythingLocked(deactivateSession: true)
            guard !_wanted else { return }
            finalizeMetricsLocked(at: stopBoundaryNs)
            transitionStateLocked(.off)
        }
    }

    // MARK: - Unit lifecycle (called on `queue`)

    private func startUnitLocked(
        sampleRate: Double,
        isReplacementUnit: Bool,
        allowImmediateRetry: Bool,
        expectedCancel: UInt64
    ) throws {
        guard isCancelEpochCurrent(expectedCancel), _wanted else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }
        cancelPendingRestartLocked(countAsCancelled: false)
        cancelSilentStartLocked()
        if _streamStarted || runner.isActive {
            stopUnitLocked()
            guard isCancelEpochCurrent(expectedCancel), _wanted else { return }
        }

        unitGeneration &+= 1
        let thisUnitGen = unitGeneration
        let snapBefore = mic_rt_snapshot(rtState)
        callbackCountAtUnitStart = snapBefore.callbackCount
        silentOutputCallbackCountAtUnitStart = snapBefore.silentOutputCallbackCount
        unitStartedNs = nowNs()
        currentUnitIsReplacement = isReplacementUnit

        // Clear visible level and show `.recovering` / `.starting` until a fresh callback arrives.
        mic_rt_clear_level(rtState)
        transitionStateLocked(isReplacementUnit ? .recovering : .starting)

        do {
            let outcome = try runner.start(
                useVoiceProcessing: _voiceProcessingActive,
                sampleRate: sampleRate,
                rtState: rtState,
                onWillStart: { unitFormat, unitLatencySeconds, onDevice in
                    let ioBuffer = self.sessionController.currentIOBufferDurationSeconds
                    let sessionLatency = self.sessionController.currentInputLatencySeconds
                    let totalLatency = max(0.0, sessionLatency) + max(0.0, unitLatencySeconds)
                    let timing = StreamTiming(unitFormat, buffer: ioBuffer, latency: totalLatency)
                    self.emitWillStartLocked(timing: timing, onDevice: onDevice)
                    return self.isCancelEpochCurrent(expectedCancel) && self._wanted
                },
                onWillStopBeforeCleanup: {
                    self.emitWillStopIfStartedLocked()
                }
            )

            guard case .started(let startResult) = outcome else {
                return
            }

            if !isCancelEpochCurrent(expectedCancel) || !_wanted {
                stopUnitLocked()
                return
            }

            if isReplacementUnit {
                restartPolicy.recordReplacementUnitStart()
            }

            var diag = startResult.diagnostics
            let totalSilent = mic_rt_snapshot(rtState).silentOutputCallbackCount
            diag.silentOutputCallbackCount = totalSilent >= silentOutputCallbackCountAtUnitStart
                ? (totalSilent - silentOutputCallbackCountAtUnitStart)
                : 0
            diag.sessionSilentOutputCallbackCount = totalSilent
            _audioUnitDiagnostics = diag
            let newFormat = startResult.format
            let formatChanged = newFormat != _format
            _format = newFormat
            if formatChanged, let onFormatChange = _onFormatChange {
                onFormatChange(newFormat)
                guard isCancelEpochCurrent(expectedCancel), _wanted else { return }
            }

            scheduleSilentStartCheckLocked(unitGen: thisUnitGen, expectedCancel: expectedCancel)
        } catch {
            emitWillStopIfStartedLocked()
            if !isCancelEpochCurrent(expectedCancel) || !_wanted {
                return
            }
            if AudioSessionController.isBackgroundRecordingRefused(error, isAppActive: _isAppActive) {
                enterNeedsForegroundImmediatelyLocked(error: error, expectedCancel: expectedCancel)
                return
            }
            if allowImmediateRetry,
               case AudioUnitRunnerError.stoppedImmediatelyAfterStart = error {
                scheduleRestartLocked(
                    error: error,
                    silent: false,
                    keepSessionActive: true,
                    expectedCancel: expectedCancel
                )
                return
            }
            throw error
        }
    }

    private func reconfigureAndRestartUnitLocked(
        keepSessionActive: Bool,
        trigger: String,
        consumeRestartBudget: Bool,
        expectedCancel: UInt64
    ) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }

        // Continue stopping/rebuilding only after UIKit returns the background task identifier.
        beginBackgroundTaskBeforeStoppingLocked(name: "MicLinkRebuild", expectedCancel: expectedCancel) { [weak self] in
            guard let self else { return }
            if consumeRestartBudget {
                guard self.restartPolicy.requestImmediateRebuild(at: self.nowSeconds()) else {
                    self.handleRestartBudgetExhaustedLocked(error: nil, expectedCancel: expectedCancel)
                    return
                }
            }

            self.cancelPendingRestartLocked(countAsCancelled: true)
            self.cancelSilentStartLocked()
            self.stopUnitLocked()
            guard self._wanted, self.isCancelEpochCurrent(expectedCancel) else {
                if !self._wanted {
                    self.endBackgroundTask()
                }
                return
            }
            mic_rt_clear_level(self.rtState)
            self.transitionStateLocked(.recovering)

            do {
                let configured = try self.sessionController.configure(
                    settings: self._settings,
                    activate: !keepSessionActive,
                    now: self.nowSeconds()
                )
                guard self.isCancelEpochCurrent(expectedCancel), self._wanted else {
                    if !keepSessionActive {
                        self.sessionController.deactivate()
                    }
                    self.endBackgroundTask()
                    return
                }
                self.recordSessionSnapshotLocked(trigger: trigger, expectedCancel: expectedCancel)

                guard self.sessionController.isInputAvailable else {
                    self.enterNoInputAvailableLocked(expectedCancel: expectedCancel)
                    return
                }

                self._voiceProcessingActive = configured.voiceProcessingActive
                try self.startUnitLocked(
                    sampleRate: configured.sampleRate,
                    isReplacementUnit: true,
                    allowImmediateRetry: true,
                    expectedCancel: expectedCancel
                )
            } catch {
                self.handleActivationOrStartErrorLocked(
                    error: error,
                    keepSessionActive: keepSessionActive,
                    expectedCancel: expectedCancel
                )
            }
        }
    }

    private func handleActivationOrStartErrorLocked(
        error: Error,
        keepSessionActive: Bool,
        expectedCancel: UInt64
    ) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        _lastActivationError = AudioSessionController.describeError(error)

        if AudioSessionController.isBackgroundRecordingRefused(error, isAppActive: _isAppActive) {
            enterNeedsForegroundImmediatelyLocked(error: error, expectedCancel: expectedCancel)
            return
        }

        scheduleRestartLocked(
            error: error,
            silent: false,
            keepSessionActive: keepSessionActive,
            expectedCancel: expectedCancel
        )
    }

    /// When recording is refused in the background, latch background refusal and transition to `.needsForeground`
    /// immediately without consuming any retry budget. Keep the background task alive until notification
    /// submission and diagnostic persistence complete.
    private func enterNeedsForegroundImmediatelyLocked(error: Error, expectedCancel: UInt64) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        _lastActivationError = AudioSessionController.describeError(error)
        _backgroundRefusalLatched = true
        cancelPendingBackgroundTransitionLocked()
        cancelPendingRestartLocked(countAsCancelled: true)
        cancelSilentStartLocked()
        cancelMissingInputWorkLocked()
        stopInterruptionRetryTimerLocked()
        stopUnitLocked()
        guard _wanted, isCancelEpochCurrent(expectedCancel) else {
            if !_wanted {
                endBackgroundTask()
            }
            return
        }
        mic_rt_clear_level(rtState)

        recordSessionSnapshotLocked(trigger: "Background recording refused", expectedCancel: expectedCancel)
        transitionStateLocked(.needsForeground)
        notifyNeedsForegroundAndEndBackgroundTaskLocked(expectedCancel: expectedCancel)
    }

    private func scheduleRestartLocked(
        error: Error?,
        silent: Bool,
        keepSessionActive: Bool,
        expectedCancel: UInt64
    ) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }

        if let error, AudioSessionController.isBackgroundRecordingRefused(error, isAppActive: _isAppActive) {
            enterNeedsForegroundImmediatelyLocked(error: error, expectedCancel: expectedCancel)
            return
        }

        // Continue stopping the unit only after UIKit returns a background task identifier.
        beginBackgroundTaskBeforeStoppingLocked(name: "MicLinkRecovery", expectedCancel: expectedCancel) { [weak self] in
            guard let self else { return }
            self.stopInterruptionRetryTimerLocked()
            self.cancelPendingRestartLocked(countAsCancelled: true)
            self.cancelSilentStartLocked()
            self.stopUnitLocked()
            guard self._wanted, self.isCancelEpochCurrent(expectedCancel) else {
                if !self._wanted {
                    self.endBackgroundTask()
                }
                return
            }
            mic_rt_clear_level(self.rtState)

            let nowSec = self.nowSeconds()
            let delay: Double? = silent
                ? self.restartPolicy.requestRestartAfterSilence(at: nowSec)
                : self.restartPolicy.requestRestart(at: nowSec)

            guard let waitSeconds = delay else {
                self.handleRestartBudgetExhaustedLocked(error: error, expectedCancel: expectedCancel)
                return
            }

            // Transition immediately to `.recovering` while unit is stopped during backoff.
            self.transitionStateLocked(.recovering)

            let currentGen = self.generation
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      self._wanted,
                      self.generation == currentGen,
                      self.isCancelEpochCurrent(expectedCancel),
                      !(self._backgroundRefusalLatched && !self._isAppActive) else { return }
                self.pendingRestartWork = nil
                do {
                    let configured = try self.sessionController.configure(
                        settings: self._settings,
                        activate: !keepSessionActive,
                        now: self.nowSeconds()
                    )
                    guard self.isCancelEpochCurrent(expectedCancel), self._wanted else {
                        if !keepSessionActive {
                            self.sessionController.deactivate()
                        }
                        self.endBackgroundTask()
                        return
                    }
                    self.recordSessionSnapshotLocked(
                        trigger: keepSessionActive ? "Unit restart" : "Activation (retry)",
                        expectedCancel: expectedCancel
                    )
                    guard self.sessionController.isInputAvailable else {
                        self.enterNoInputAvailableLocked(expectedCancel: expectedCancel)
                        return
                    }
                    self._voiceProcessingActive = configured.voiceProcessingActive
                    try self.startUnitLocked(
                        sampleRate: configured.sampleRate,
                        isReplacementUnit: true,
                        allowImmediateRetry: false,
                        expectedCancel: expectedCancel
                    )
                } catch {
                    self.handleActivationOrStartErrorLocked(
                        error: error,
                        keepSessionActive: false,
                        expectedCancel: expectedCancel
                    )
                }
            }
            self.pendingRestartWork = work
            #if DEBUG
            if !self.debugManualTimers {
                self.queue.asyncAfter(deadline: .now() + waitSeconds, execute: work)
            }
            #else
            self.queue.asyncAfter(deadline: .now() + waitSeconds, execute: work)
            #endif
        }
    }

    private func handleRestartBudgetExhaustedLocked(error: Error?, expectedCancel: UInt64) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        stopInterruptionRetryTimerLocked()
        cancelPendingRestartLocked(countAsCancelled: false)
        cancelSilentStartLocked()
        cancelMissingInputWorkLocked()
        stopUnitLocked()
        guard _wanted, isCancelEpochCurrent(expectedCancel) else {
            if !_wanted {
                endBackgroundTask()
            }
            return
        }
        mic_rt_clear_level(rtState)

        if !_isAppActive {
            _backgroundRefusalLatched = true
            transitionStateLocked(.needsForeground)
            notifyNeedsForegroundAndEndBackgroundTaskLocked(expectedCancel: expectedCancel)
        } else {
            _wanted = false
            cancelTimersLocked(countPendingRetryAsCancelled: false)
            let stopBoundaryNs = nowNs()
            sessionController.deactivate()
            finalizeMetricsLocked(at: stopBoundaryNs)
            let message = error.map(AudioSessionController.describeError)
                ?? "Microphone stopped delivering audio callbacks."
            _lastActivationError = message
            transitionStateLocked(.hardwareFailure(message))
            endBackgroundTask()
        }
    }

    private func pollResumeDuringInterruptionLocked(expectedCancel: UInt64) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }
        let previousState = _state
        switch previousState {
        case .interrupted, .microphoneCoveredOrMuted:
            guard !runner.isActive else { return }
        default:
            return
        }

        stopUnitLocked()
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }

        do {
            let configured = try sessionController.configure(
                settings: _settings,
                activate: true,
                now: nowSeconds()
            )
            guard isCancelEpochCurrent(expectedCancel), _wanted else {
                sessionController.deactivate()
                return
            }
            recordSessionSnapshotLocked(trigger: "Resume (interruption poll)", expectedCancel: expectedCancel)
            guard sessionController.isInputAvailable else {
                enterNoInputAvailableLocked(expectedCancel: expectedCancel)
                return
            }
            _voiceProcessingActive = configured.voiceProcessingActive
            try startUnitLocked(
                sampleRate: configured.sampleRate,
                isReplacementUnit: true,
                allowImmediateRetry: true,
                expectedCancel: expectedCancel
            )
        } catch {
            guard isCancelEpochCurrent(expectedCancel), _wanted else { return }
            _lastActivationError = AudioSessionController.describeError(error)

            if AudioSessionController.isBackgroundRecordingRefused(error, isAppActive: _isAppActive) {
                enterNeedsForegroundImmediatelyLocked(error: error, expectedCancel: expectedCancel)
                return
            }

            if AudioSessionController.isSessionBusyDuringInterruption(error) {
                // Another app or Siri still holds the audio session; restore interrupted state and keep polling.
                transitionStateLocked(previousState)
                return
            }

            // Other recoverable start/activation errors must schedule backoff recovery instead of stranding.
            stopInterruptionRetryTimerLocked()
            handleActivationOrStartErrorLocked(
                error: error,
                keepSessionActive: false,
                expectedCancel: expectedCancel
            )
        }
    }

    private func attemptResumeLocked(
        trigger: String,
        consumeRestartBudget: Bool,
        expectedCancel: UInt64,
        recheckRemaining: Int? = nil,
        allowWhileRunning: Bool = false
    ) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }
        guard _state != .running || allowWhileRunning else { return }

        cancelPendingBackgroundTransitionLocked()
        cancelPendingRestartLocked(countAsCancelled: false)
        cancelSilentStartLocked()
        cancelResumeInputRecheckLocked()
        stopUnitLocked()
        guard _wanted, isCancelEpochCurrent(expectedCancel) else {
            if !_wanted {
                endBackgroundTask()
            }
            return
        }

        if sessionController.recordPermissionDenied {
            _wanted = false
            cancelTimersLocked(countPendingRetryAsCancelled: false)
            finalizeMetricsLocked()
            transitionStateLocked(.permissionDenied)
            endBackgroundTask()
            return
        }

        // Configure and activate BEFORE checking input availability.
        do {
            let configured = try sessionController.configure(
                settings: _settings,
                activate: true,
                now: nowSeconds()
            )
            guard isCancelEpochCurrent(expectedCancel), _wanted else {
                sessionController.deactivate()
                return
            }
            recordSessionSnapshotLocked(trigger: trigger, expectedCancel: expectedCancel)

            if !sessionController.isInputAvailable {
                let remaining = recheckRemaining ?? inputRecheckCount
                if remaining > 0 {
                    transitionStateLocked(.recovering)
                    let currentGen = generation
                    let work = DispatchWorkItem { [weak self] in
                        guard let self,
                              self._wanted,
                              self.generation == currentGen,
                              self.isCancelEpochCurrent(expectedCancel),
                              !(self._backgroundRefusalLatched && !self._isAppActive) else { return }
                        self.resumeInputRecheckWork = nil
                        if self.sessionController.isInputAvailable {
                            self.finishResumeAfterInputReadyLocked(
                                configured: configured,
                                consumeRestartBudget: consumeRestartBudget,
                                expectedCancel: expectedCancel
                            )
                        } else if remaining - 1 > 0 {
                            self.attemptResumeLocked(
                                trigger: trigger,
                                consumeRestartBudget: consumeRestartBudget,
                                expectedCancel: expectedCancel,
                                recheckRemaining: remaining - 1
                            )
                        } else {
                            self.enterNoInputAvailableLocked(expectedCancel: expectedCancel)
                        }
                    }
                    resumeInputRecheckWork = work
                    queue.asyncAfter(deadline: .now() + inputRecheckDelaySeconds, execute: work)
                    return
                }
                enterNoInputAvailableLocked(expectedCancel: expectedCancel)
                return
            }

            finishResumeAfterInputReadyLocked(
                configured: configured,
                consumeRestartBudget: consumeRestartBudget,
                expectedCancel: expectedCancel
            )
        } catch {
            handleActivationOrStartErrorLocked(
                error: error,
                keepSessionActive: false,
                expectedCancel: expectedCancel
            )
        }
    }

    private func finishResumeAfterInputReadyLocked(
        configured: (voiceProcessingActive: Bool, sampleRate: Double),
        consumeRestartBudget: Bool,
        expectedCancel: UInt64
    ) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }

        if consumeRestartBudget {
            guard restartPolicy.requestImmediateRebuild(at: nowSeconds()) else {
                handleRestartBudgetExhaustedLocked(error: nil, expectedCancel: expectedCancel)
                return
            }
        }

        cancelMissingInputWorkLocked()
        missingInputRetryAttempt = 0
        _voiceProcessingActive = configured.voiceProcessingActive
        startWatchdogLocked()
        do {
            try startUnitLocked(
                sampleRate: configured.sampleRate,
                isReplacementUnit: true,
                allowImmediateRetry: true,
                expectedCancel: expectedCancel
            )
        } catch {
            handleActivationOrStartErrorLocked(
                error: error,
                keepSessionActive: false,
                expectedCancel: expectedCancel
            )
        }
    }

    /// Acquire background protection before stopping the unit and entering `.noInputAvailable`.
    private func enterNoInputAvailableLocked(expectedCancel: UInt64) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }

        beginBackgroundTaskBeforeStoppingLocked(name: "MicLinkNoInputRetry", expectedCancel: expectedCancel) { [weak self] in
            guard let self else { return }
            if self.sessionController.isInputAvailable && self.runner.isActive {
                self.endBackgroundTask()
                return
            }
            self.cancelPendingRestartLocked(countAsCancelled: true)
            self.cancelSilentStartLocked()
            self.cancelMissingInputDebounceLocked()
            self.stopUnitLocked()
            guard self._wanted, self.isCancelEpochCurrent(expectedCancel) else {
                if !self._wanted {
                    self.endBackgroundTask()
                }
                return
            }
            mic_rt_clear_level(self.rtState)
            self.transitionStateLocked(.noInputAvailable)
            self.scheduleMissingInputRetryLocked(expectedCancel: expectedCancel, acquireBackgroundTask: false)
        }
    }

    private func scheduleMissingInputRetryLocked(expectedCancel: UInt64, acquireBackgroundTask: Bool = true) {
        cancelMissingInputRetryLocked()
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }
        guard missingInputRetryAttempt < missingInputRetryDelays.count else {
            endBackgroundTask()
            return
        }

        let delay = missingInputRetryDelays[missingInputRetryAttempt]
        missingInputRetryAttempt += 1
        if acquireBackgroundTask {
            beginBackgroundTask(name: "MicLinkNoInputRetry")
        }

        let currentGen = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self._wanted,
                  self.generation == currentGen,
                  self.isCancelEpochCurrent(expectedCancel),
                  self._state == .noInputAvailable,
                  !(self._backgroundRefusalLatched && !self._isAppActive) else { return }
            self.missingInputRetryWork = nil

            if self.sessionController.isInputAvailable {
                self.attemptResumeLocked(
                    trigger: "Resume (Input retry)",
                    consumeRestartBudget: true,
                    expectedCancel: expectedCancel
                )
            } else {
                self.scheduleMissingInputRetryLocked(expectedCancel: expectedCancel)
            }
        }
        missingInputRetryWork = work
        #if DEBUG
        if !debugManualTimers {
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
        #else
        queue.asyncAfter(deadline: .now() + delay, execute: work)
        #endif
    }

    // MARK: - Watchdog, silent-start check, and interruption timer

    private func startWatchdogLocked() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        watchdogTick = 0
        #if DEBUG
        if debugManualTimers { return }
        #endif
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            self?.watchdogFiredLocked()
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func watchdogFiredLocked() {
        guard _wanted else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }
        watchdogTick &+= 1
        let expectedCancel = currentCancelEpoch()

        // Check category guard once per second (10 ticks at 100ms) while unit is active.
        if watchdogTick % 10 == 0, runner.isActive {
            evaluateCategoryGuardLocked(nowSec: nowSeconds(), expectedCancel: expectedCancel)
        }

        guard runner.isActive else { return }
        guard pendingBackgroundStopToken == nil else { return }

        let snap = mic_rt_snapshot(rtState)

        // If an oversized slice was rejected by the real-time callback, resize off-audio-thread & restart.
        if snap.oversizedBufferCount > _lastObservedOversizedBufferCount {
            _lastObservedOversizedBufferCount = snap.oversizedBufferCount
            if snap.lastRejectedFrameCount > mic_rt_buffer_capacity_frames(rtState) {
                resizeBufferAndRestartLocked(
                    newCapacityFrames: snap.lastRejectedFrameCount,
                    trigger: "Buffer resized after oversized slice (\(snap.lastRejectedFrameCount) fr)",
                    expectedCancel: expectedCancel
                )
                return
            }
        }

        let nowSec = nowSeconds()
        let hasCallbackSinceUnitStart = snap.callbackCount > callbackCountAtUnitStart
            && snap.lastCallbackNs >= unitStartedNs
        let lastSec = Double(snap.lastCallbackNs) / 1_000_000_000.0
        let isStalledNow = snap.lastCallbackNs != 0 && restartPolicy.isStalled(lastCallbackAt: lastSec, now: nowSec)

        // Require a FRESH callback (not already stalled) before promoting to `.running`.
        if hasCallbackSinceUnitStart && !isStalledNow {
            restartPolicy.recordAudioReceived()
            cancelSilentStartLocked()
            stopInterruptionRetryTimerLocked()
            endBackgroundTask()

            if _state == .starting || _state == .recovering {
                if currentUnitIsReplacement {
                    restartPolicy.recordSuccessfulRecovery()
                    currentUnitIsReplacement = false
                }
                if sessionController.isSystemInputMuted {
                    transitionStateLocked(.microphoneCoveredOrMuted("System or accessory microphone mute is on"))
                } else {
                    transitionStateLocked(.running)
                }
            }
        } else if hasCallbackSinceUnitStart && isStalledNow {
            // Stall > 1 second while running (or after initial callback stopped arriving): restart unit.
            scheduleRestartLocked(
                error: nil,
                silent: false,
                keepSessionActive: true,
                expectedCancel: expectedCancel
            )
        }
    }

    private func evaluateCategoryGuardLocked(nowSec: Double, expectedCancel: UInt64) {
        let outcome = sessionController.guardCategory(
            settings: _settings,
            voiceProcessingActive: _voiceProcessingActive,
            now: nowSec
        )
        switch outcome {
        case .unchanged:
            break
        case .repaired:
            _categoryGuardCount += 1
            _categoryRepairSuccessCount += 1
            recordSessionSnapshotLocked(trigger: "Category guard repaired", expectedCancel: expectedCancel)
        case .failed(let message):
            _categoryGuardCount += 1
            _categoryRepairFailureCount += 1
            _lastCategoryRepairError = message
            recordSessionSnapshotLocked(trigger: "Category guard repair failed", expectedCancel: expectedCancel)
        case .suppressed(let message):
            _categoryGuardCount += 1
            _categoryRepairSuppressedCount += 1
            _lastCategoryRepairError = message
            recordSessionSnapshotLocked(trigger: "Category guard repair suppressed", expectedCancel: expectedCancel)
        }
    }

    private func scheduleSilentStartCheckLocked(unitGen: UInt64, expectedCancel: UInt64) {
        cancelSilentStartLocked()
        let currentGen = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self._wanted,
                  self.generation == currentGen,
                  self.unitGeneration == unitGen,
                  self.isCancelEpochCurrent(expectedCancel),
                  self._state == .starting || self._state == .recovering else { return }

            let snap = mic_rt_snapshot(self.rtState)
            let hasCallbackSinceUnitStart = snap.callbackCount > self.callbackCountAtUnitStart
                && snap.lastCallbackNs >= self.unitStartedNs
            let nowSec = self.nowSeconds()
            let lastSec = Double(snap.lastCallbackNs) / 1_000_000_000.0
            let isFresh = hasCallbackSinceUnitStart
                && snap.lastCallbackNs != 0
                && !self.restartPolicy.isStalled(lastCallbackAt: lastSec, now: nowSec)

            if !isFresh {
                // No fresh audio callbacks arrived -> start/resume failed.
                self.scheduleRestartLocked(
                    error: AudioUnitRunnerError.stoppedImmediatelyAfterStart,
                    silent: !hasCallbackSinceUnitStart,
                    keepSessionActive: true,
                    expectedCancel: expectedCancel
                )
            } else {
                self.restartPolicy.recordAudioReceived()
                if self.currentUnitIsReplacement {
                    self.restartPolicy.recordSuccessfulRecovery()
                    self.currentUnitIsReplacement = false
                }
                self.stopInterruptionRetryTimerLocked()
                self.endBackgroundTask()
                if self.sessionController.isSystemInputMuted {
                    self.transitionStateLocked(.microphoneCoveredOrMuted("System or accessory microphone mute is on"))
                } else {
                    self.transitionStateLocked(.running)
                }
            }
        }
        silentStartWork = work
        #if DEBUG
        if !debugManualTimers {
            queue.asyncAfter(deadline: .now() + restartPolicy.silentStartTimeoutSeconds, execute: work)
        }
        #else
        queue.asyncAfter(deadline: .now() + restartPolicy.silentStartTimeoutSeconds, execute: work)
        #endif
    }

    private func startInterruptionRetryTimerLocked(expectedCancel: UInt64) {
        stopInterruptionRetryTimerLocked()
        let handler: () -> Void = { [weak self] in
            guard let self, self._wanted, self.isCancelEpochCurrent(expectedCancel) else { return }
            guard !(self._backgroundRefusalLatched && !self._isAppActive) else {
                self.stopInterruptionRetryTimerLocked()
                return
            }
            switch self._state {
            case .interrupted, .microphoneCoveredOrMuted:
                if !self.runner.isActive {
                    self.pollResumeDuringInterruptionLocked(expectedCancel: expectedCancel)
                } else {
                    self.stopInterruptionRetryTimerLocked()
                }
            default:
                self.stopInterruptionRetryTimerLocked()
            }
        }
        #if DEBUG
        if debugManualTimers {
            debugInterruptionRetryAction = handler
            return
        }
        #endif
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = interruptionRetryIntervalSeconds
        let leewayMs = interval >= 1.0 ? 250 : 10
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(leewayMs))
        timer.setEventHandler(handler: handler)
        timer.resume()
        interruptionRetryTimer = timer
    }

    private func stopInterruptionRetryTimerLocked() {
        interruptionRetryTimer?.cancel()
        interruptionRetryTimer = nil
        #if DEBUG
        debugInterruptionRetryAction = nil
        #endif
    }

    private func cancelPendingRestartLocked(countAsCancelled: Bool) {
        if let work = pendingRestartWork {
            work.cancel()
            pendingRestartWork = nil
            if countAsCancelled {
                restartPolicy.recordScheduledRetryCancelled()
            }
        }
    }

    private func cancelSilentStartLocked() {
        silentStartWork?.cancel()
        silentStartWork = nil
    }

    private func cancelMissingInputDebounceLocked() {
        missingInputDebounceWork?.cancel()
        missingInputDebounceWork = nil
    }

    private func cancelMissingInputRetryLocked() {
        missingInputRetryWork?.cancel()
        missingInputRetryWork = nil
    }

    private func cancelMissingInputWorkLocked() {
        cancelMissingInputDebounceLocked()
        cancelMissingInputRetryLocked()
    }

    private func cancelResumeInputRecheckLocked() {
        resumeInputRecheckWork?.cancel()
        resumeInputRecheckWork = nil
    }

    private func cancelTimersLocked(countPendingRetryAsCancelled: Bool) {
        cancelPendingRestartLocked(countAsCancelled: countPendingRetryAsCancelled)
        cancelSilentStartLocked()
        cancelMissingInputWorkLocked()
        cancelResumeInputRecheckLocked()
        backgroundTaskFallbackWork?.cancel()
        backgroundTaskFallbackWork = nil
        stopInterruptionRetryTimerLocked()
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func finalizeMetricsLocked(at boundaryNs: UInt64? = nil) {
        if _finalizedAtNs == nil && _sessionStartNs != nil {
            let snap = mic_rt_snapshot(rtState)
            var finalNs = boundaryNs ?? nowNs()
            if snap.callbackCount > 0 && snap.lastCallbackNs > finalNs {
                finalNs = snap.lastCallbackNs
            }
            if let startNs = _sessionStartNs, startNs > finalNs {
                finalNs = startNs
            }
            _finalizedAtNs = finalNs
            if _bgActiveEpoch != 0 && _bgExitedNs == nil {
                var bgFinalNs = finalNs
                if snap.bgStatsEpoch == _bgActiveEpoch && snap.bgLastCallbackNs > bgFinalNs {
                    bgFinalNs = snap.bgLastCallbackNs
                }
                if _bgEnteredNs > bgFinalNs {
                    bgFinalNs = _bgEnteredNs
                }
                _bgExitedNs = bgFinalNs
                mic_rt_set_background_active(rtState, false, bgFinalNs)
            }
        }
    }

    private func teardownEverythingLocked(deactivateSession: Bool) {
        _wanted = false
        _backgroundRefusalLatched = false
        currentUnitIsReplacement = false
        generation &+= 1
        unitGeneration &+= 1
        cancelPendingBackgroundTransitionLocked()
        cancelTimersLocked(countPendingRetryAsCancelled: true)
        stopUnitLocked()
        guard !_wanted else { return }
        mic_rt_clear_level(rtState)
        if deactivateSession {
            sessionController.deactivate()
        }
        endBackgroundTask()
    }

    private func emitWillStartLocked(timing: StreamTiming, onDevice: Bool) {
        assert(!_streamStarted, "Unbalanced stream event: willStart while already started")
        _timing = timing
        _streamStarted = true
        if let handler = _onStreamEvent {
            handler(.willStart(timing, onDevice: onDevice))
        }
    }

    private func emitWillStopIfStartedLocked() {
        guard _streamStarted else { return }
        _streamStarted = false
        if let handler = _onStreamEvent {
            handler(.willStop)
        }
    }

    private func stopUnitLocked() {
        let genBefore = unitGeneration
        emitWillStopIfStartedLocked()
        guard unitGeneration == genBefore || !_wanted else { return }
        runner.stop(rtState: rtState)
    }

    private func abandonUnitLocked() {
        let genBefore = unitGeneration
        emitWillStopIfStartedLocked()
        guard unitGeneration == genBefore || !_wanted else { return }
        runner.abandon(rtState: rtState)
    }

    private func wireRunnerCallbacks(_ targetRunner: AudioUnitRunning) {
        targetRunner.onMaxFramesPerSliceChanged = { [weak self] newMaxFrames in
            self?.handleMaxFramesPerSliceChanged(newMaxFrames)
        }
    }

    /// Off-audio-thread handling when the unit's effective maximum frames per slice grows.
    func handleMaxFramesPerSliceChanged(_ newMaxFrames: UInt32) {
        queue.async { [weak self] in
            guard let self, self._wanted else { return }
            self._audioUnitDiagnostics?.effectiveMaxFramesPerSlice = newMaxFrames
            guard newMaxFrames > mic_rt_buffer_capacity_frames(self.rtState) else { return }
            self.resizeBufferAndRestartLocked(
                newCapacityFrames: newMaxFrames,
                trigger: "Max frames per slice increased to \(newMaxFrames)",
                expectedCancel: self.currentCancelEpoch()
            )
        }
    }

    private func resizeBufferAndRestartLocked(
        newCapacityFrames: UInt32,
        trigger: String,
        expectedCancel: UInt64
    ) {
        guard _wanted, isCancelEpochCurrent(expectedCancel) else { return }
        guard !(_backgroundRefusalLatched && !_isAppActive) else { return }

        beginBackgroundTaskBeforeStoppingLocked(name: "MicLinkResize", expectedCancel: expectedCancel) { [weak self] in
            guard let self else { return }
            guard self.restartPolicy.requestImmediateRebuild(at: self.nowSeconds()) else {
                self.handleRestartBudgetExhaustedLocked(error: nil, expectedCancel: expectedCancel)
                return
            }

            self.cancelPendingRestartLocked(countAsCancelled: true)
            self.cancelSilentStartLocked()
            self.stopUnitLocked()
            guard self._wanted, self.isCancelEpochCurrent(expectedCancel) else {
                if !self._wanted {
                    self.endBackgroundTask()
                }
                return
            }
            mic_rt_clear_level(self.rtState)
            self.transitionStateLocked(.recovering)

            guard mic_rt_resize_buffer(self.rtState, newCapacityFrames) else {
                self.handleRestartBudgetExhaustedLocked(
                    error: AudioUnitRunnerError.bufferResizeFailed(requestedFrames: newCapacityFrames),
                    expectedCancel: expectedCancel
                )
                return
            }

            self.recordSessionSnapshotLocked(trigger: trigger, expectedCancel: expectedCancel)
            do {
                try self.startUnitLocked(
                    sampleRate: self.sessionController.currentSampleRate,
                    isReplacementUnit: true,
                    allowImmediateRetry: true,
                    expectedCancel: expectedCancel
                )
            } catch {
                self.handleActivationOrStartErrorLocked(
                    error: error,
                    keepSessionActive: true,
                    expectedCancel: expectedCancel
                )
            }
        }
    }

    // MARK: - Notifications & System Events

    private func installAppObservers() {
        let center = NotificationCenter.default

        appObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleAppActiveChangedEvent(true)
        })

        appObservers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleAppActiveChangedEvent(false)
        })

        appObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleAppActiveChangedEvent(false)
        })
    }

    private func installAudioSessionObservers() {
        removeAudioSessionObservers()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: nil
        ) { [weak self] note in
            self?.handleInterruptionNotification(note)
        })

        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { [weak self] note in
            self?.handleRouteChangeNotification(note)
        })

        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.handleMediaServicesResetEvent()
        })

        sessionObservers.append(center.addObserver(
            forName: AVAudioApplication.inputMuteStateChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let isMuted = (note.userInfo?[AVAudioApplication.muteStateKey] as? NSNumber)?.boolValue
                ?? AVAudioApplication.shared.isInputMuted
            self?.handleSystemInputMuteChangedEvent(isMuted)
        })
    }

    private func removeAudioSessionObservers() {
        let center = NotificationCenter.default
        for observer in sessionObservers {
            center.removeObserver(observer)
        }
        sessionObservers.removeAll()
    }

    private func handleInterruptionNotification(_ note: Notification) {
        guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }
        let parsedReason = AudioSessionController.interruptionReason(from: note.userInfo)
        let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
        handleInterruptionEvent(type: type, reason: parsedReason.reason, reasonText: parsedReason.text, shouldResume: shouldResume)
    }

    private func handleRouteChangeNotification(_ note: Notification) {
        let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        handleRouteChangeEvent(reason: reason)
    }

    // MARK: - Event handlers (also callable directly from unit tests)

    func handleInterruptionEvent(
        type: AVAudioSession.InterruptionType,
        reason: AVAudioSession.InterruptionReason?,
        reasonText: String? = nil,
        shouldResume: Bool = false
    ) {
        let resolvedText = reasonText ?? AudioSessionController.interruptionReason(from: reason)
        queue.async { [weak self] in
            guard let self, self._wanted else { return }
            let expectedCancel = self.currentCancelEpoch()
            switch type {
            case .began:
                self.notifyInterruptionOnsetLocked()
                self.emitInterruptionLocked(
                    InterruptionEvent(timestamp: Date(), reason: resolvedText),
                    expectedCancel: expectedCancel
                )
                // While background refusal is latched and inactive, keep `.needsForeground` stable.
                if self._backgroundRefusalLatched && !self._isAppActive {
                    return
                }

                let isBuiltInMicMuted = (reason == .builtInMicMuted)
                self.beginBackgroundTaskBeforeStoppingLocked(
                    name: "MicLinkInterruption",
                    expectedCancel: expectedCancel,
                    systemStoppedUnit: true
                ) { [weak self] in
                    guard let self else { return }
                    self.cancelPendingRestartLocked(countAsCancelled: true)
                    self.cancelSilentStartLocked()
                    self.cancelMissingInputWorkLocked()
                    self.stopUnitLocked()
                    guard self._wanted, self.isCancelEpochCurrent(expectedCancel) else {
                        if !self._wanted {
                            self.endBackgroundTask()
                        }
                        return
                    }
                    mic_rt_clear_level(self.rtState)

                    if isBuiltInMicMuted {
                        self.transitionStateLocked(.microphoneCoveredOrMuted(resolvedText))
                    } else {
                        self.transitionStateLocked(.interrupted(resolvedText))
                    }

                    self.startInterruptionRetryTimerLocked(expectedCancel: expectedCancel)
                }

            case .ended:
                // Treat shouldResume as a hint; record it and attempt resume,
                // judging success strictly by whether real audio callbacks arrive.
                let hintLabel = shouldResume ? "yes" : "no"
                self.emitInterruptionLocked(
                    InterruptionEvent(timestamp: Date(), reason: "Interruption ended (shouldResume: \(hintLabel))"),
                    expectedCancel: expectedCancel
                )
                // While background refusal is latched and inactive, prohibit activation/start.
                if self._backgroundRefusalLatched && !self._isAppActive {
                    return
                }

                let resumeTrigger = "Resume (Interruption ended, shouldResume=\(hintLabel))"
                let performResume: @Sendable () -> Void = { [weak self] in
                    guard let self else { return }
                    self.stopInterruptionRetryTimerLocked()
                    self.attemptResumeLocked(
                        trigger: resumeTrigger,
                        consumeRestartBudget: true,
                        expectedCancel: expectedCancel,
                        allowWhileRunning: true
                    )
                }
                if self.replacePendingBackgroundActionLocked(performResume) {
                    return
                }
                if self._state != .running && self.runner.isActive {
                    self.beginBackgroundTaskBeforeStoppingLocked(
                        name: "MicLinkInterruptionResume",
                        expectedCancel: expectedCancel,
                        action: performResume
                    )
                    return
                }

                self.stopInterruptionRetryTimerLocked()
                self.attemptResumeLocked(
                    trigger: resumeTrigger,
                    consumeRestartBudget: true,
                    expectedCancel: expectedCancel
                )

            @unknown default:
                break
            }
        }
    }

    func handleRouteChangeEvent(reason: AVAudioSession.RouteChangeReason?) {
        queue.async { [weak self] in
            guard let self, self._wanted else { return }
            let expectedCancel = self.currentCancelEpoch()
            let nowSec = self.nowSeconds()
            let reasonLabel = AudioSessionController.formatRouteChangeReason(reason)
            let isTopologyChange = (reason == .newDeviceAvailable || reason == .oldDeviceUnavailable)

            // While background refusal is latched and inactive, record diagnostics ONLY
            // and never activate, mutate session, or overwrite `.needsForeground`.
            if self._backgroundRefusalLatched && !self._isAppActive {
                self.recordSessionSnapshotLocked(
                    trigger: "Route change (\(reasonLabel))",
                    expectedCancel: expectedCancel
                )
                return
            }

            // Guard category and guarded preferred input on every route change.
            self.evaluateCategoryGuardLocked(nowSec: nowSec, expectedCancel: expectedCancel)

            _ = self.sessionController.applyPreferredInput(
                settings: self._settings,
                voiceProcessingActive: self._voiceProcessingActive,
                isTopologyChange: isTopologyChange,
                now: nowSec
            )

            // Log actual session & route values after every route change.
            self.recordSessionSnapshotLocked(
                trigger: "Route change (\(reasonLabel))",
                expectedCancel: expectedCancel
            )

            // Debounce transient missing-input observations when capture is active.
            if !self.sessionController.isInputAvailable {
                if self.missingInputDebounceSeconds > 0 && self.runner.isActive {
                    if self.missingInputDebounceWork == nil {
                        let currentGen = self.generation
                        let work = DispatchWorkItem { [weak self] in
                            guard let self,
                                  self._wanted,
                                  self.generation == currentGen,
                                  self.isCancelEpochCurrent(expectedCancel),
                                  !(self._backgroundRefusalLatched && !self._isAppActive) else { return }
                            self.missingInputDebounceWork = nil
                            if !self.sessionController.isInputAvailable {
                                self.enterNoInputAvailableLocked(expectedCancel: expectedCancel)
                            }
                        }
                        self.missingInputDebounceWork = work
                        #if DEBUG
                        if !self.debugManualTimers {
                            self.queue.asyncAfter(deadline: .now() + self.missingInputDebounceSeconds, execute: work)
                        }
                        #else
                        self.queue.asyncAfter(deadline: .now() + self.missingInputDebounceSeconds, execute: work)
                        #endif
                    }
                    return
                }
                self.enterNoInputAvailableLocked(expectedCancel: expectedCancel)
                return
            }

            // Input is available: cancel any pending missing-input debounce or retry.
            self.cancelMissingInputWorkLocked()
            self.missingInputRetryAttempt = 0

            // Recover from `.noInputAvailable` on EVERY relevant route notification regardless of reason.
            if self._state == .noInputAvailable {
                self.attemptResumeLocked(
                    trigger: "Resume (Route \(reasonLabel))",
                    consumeRestartBudget: true,
                    expectedCancel: expectedCancel
                )
                return
            }

            // A device arriving or departing can also free the microphone from interruption/cover states.
            if isTopologyChange {
                switch self._state {
                case .interrupted:
                    self.attemptResumeLocked(
                        trigger: "Resume (Route \(reasonLabel))",
                        consumeRestartBudget: true,
                        expectedCancel: expectedCancel
                    )
                    return
                case .microphoneCoveredOrMuted where !self.runner.isActive:
                    self.attemptResumeLocked(
                        trigger: "Resume (Route \(reasonLabel))",
                        consumeRestartBudget: true,
                        expectedCancel: expectedCancel
                    )
                    return
                case .needsForeground where self._isAppActive:
                    self._backgroundRefusalLatched = false
                    self.restartPolicy.resetWindow()
                    self.attemptResumeLocked(
                        trigger: "Resume (Route \(reasonLabel))",
                        consumeRestartBudget: false,
                        expectedCancel: expectedCancel
                    )
                    return
                default:
                    break
                }
            }

            guard self.runner.isActive else { return }

            // Never stop on route change; rebuild unit only if hardware sample rate changed.
            // Apply rolling restart budget consistently to automatic route rebuilds.
            let newRate = self.sessionController.currentSampleRate
            if abs(newRate - self._format.sampleRate) > 1.0 {
                self.reconfigureAndRestartUnitLocked(
                    keepSessionActive: true,
                    trigger: "Route sample rate change",
                    consumeRestartBudget: true,
                    expectedCancel: expectedCancel
                )
            }
        }
    }

    /// After a media services reset, discard and rebuild ALL audio objects,
    /// then wait in `.needsUserStart` for an explicit tap on Start. Do NOT restart automatically.
    func handleMediaServicesResetEvent() {
        queue.async { [weak self] in
            guard let self else { return }
            let wasWanted = self._wanted

            // Cancel every pending retry, timer, and in-flight activation.
            let expectedCancel = self.bumpCancelEpoch()
            self._wanted = false
            self._backgroundRefusalLatched = false
            self.currentUnitIsReplacement = false
            self.generation &+= 1
            self.unitGeneration &+= 1
            self.cancelPendingBackgroundTransitionLocked()
            self.cancelTimersLocked(countPendingRetryAsCancelled: true)

            // Discard orphaned audio unit and rebuild all audio objects cleanly.
            self.abandonUnitLocked()
            if !self._wanted {
                mic_rt_clear_level(self.rtState)
                self.runner = self.runnerFactory()
                self.wireRunnerCallbacks(self.runner)

                self.sessionController.resetAfterMediaServicesReset()
                self.sessionController = self.sessionFactory()
                if self.shouldInstallAudioSessionObservers && !self._isShutDown {
                    self.installAudioSessionObservers()
                }

                self.restartPolicy.resetWindow()
                self._audioUnitDiagnostics = nil
            }

            guard wasWanted, !self._wanted, self.isCancelEpochCurrent(expectedCancel) else {
                if !self._wanted {
                    self.endBackgroundTask()
                }
                return
            }

            self.finalizeMetricsLocked()
            self._mediaResetCount += 1
            self.notifyInterruptionOnsetLocked()
            self.recordSessionSnapshotLocked(trigger: "Media services reset", expectedCancel: expectedCancel)
            self.emitInterruptionLocked(
                InterruptionEvent(timestamp: Date(), reason: "Audio service restarted — tap Start to resume"),
                expectedCancel: expectedCancel
            )
            self.transitionStateLocked(.needsUserStart)
            if !self._isAppActive {
                self.notifyNeedsUserStartAndEndBackgroundTaskLocked(expectedCancel: expectedCancel)
            } else {
                self.endBackgroundTask()
            }
        }
    }

    func handleAppActiveChangedEvent(_ active: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self._isAppActive = active
            guard active, self._wanted else { return }

            // Clear background refusal latch on foreground activation.
            self._backgroundRefusalLatched = false

            // On foreground return, immediately evaluate recovery from `.needsForeground`,
            // `.noInputAvailable`, `.interrupted`, inactive `.microphoneCoveredOrMuted`,
            // or any overdue/pending restart while `.recovering`.
            let hasPendingRecovery = self.pendingRestartWork != nil || self.missingInputRetryWork != nil
            let shouldResumeNow: Bool
            switch self._state {
            case .needsForeground, .interrupted, .noInputAvailable:
                shouldResumeNow = true
            case .recovering:
                shouldResumeNow = !self.runner.isActive || hasPendingRecovery
            case .microphoneCoveredOrMuted where !self.runner.isActive:
                shouldResumeNow = true
            default:
                shouldResumeNow = hasPendingRecovery
            }

            guard shouldResumeNow else { return }

            self.restartPolicy.resetWindow()
            self.missingInputRetryAttempt = 0
            self.cancelMissingInputWorkLocked()
            self.attemptResumeLocked(
                trigger: "Resume (App became active)",
                consumeRestartBudget: false,
                expectedCancel: self.currentCancelEpoch()
            )
        }
    }

    func handleSystemInputMuteChangedEvent(_ isMuted: Bool) {
        queue.async { [weak self] in
            guard let self, self._wanted, self.runner.isActive else { return }
            if isMuted {
                if self._state == .running {
                    self.transitionStateLocked(.microphoneCoveredOrMuted("System or accessory microphone mute is on"))
                }
            } else {
                if case .microphoneCoveredOrMuted = self._state {
                    self.transitionStateLocked(.running)
                }
            }
        }
    }

    // MARK: - Internal test hooks

    func injectCallbackForTesting(samples: inout [Int16], hostTime: UInt64 = 1, nowNs: UInt64? = nil) {
        let ts = nowNs ?? self.nowNs()
        samples.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            mic_rt_process_samples(rtState, base, UInt32(buf.count), hostTime, ts)
        }
    }

    func injectRenderErrorForTesting(status: OSStatus, rejectedFrames: UInt32 = 0, nowNs: UInt64? = nil) {
        let ts = nowNs ?? self.nowNs()
        mic_rt_record_render_error(rtState, status, rejectedFrames, ts)
    }

    func injectSilentOutputCallbackForTesting() {
        var flags: AudioUnitRenderActionFlags = []
        var ts = AudioTimeStamp()
        _ = mic_rt_silent_output_callback(UnsafeMutableRawPointer(rtState), &flags, &ts, 0, 512, nil)
    }

    func runWatchdogTickForTesting() {
        performOnQueueSync {
            watchdogFiredLocked()
        }
    }

    func flushQueueForTesting() {
        performOnQueueSync {}
    }

    func enqueueOnCaptureQueueForTesting(_ work: @escaping () -> Void) {
        queue.async(execute: work)
    }

    #if DEBUG
    func setDebugManualTimersForTesting(_ enabled: Bool) {
        performOnQueueSync {
            debugManualTimers = enabled
            if enabled {
                watchdogTimer?.cancel()
                watchdogTimer = nil
                interruptionRetryTimer?.cancel()
                interruptionRetryTimer = nil
            }
        }
    }

    var debugCancelEpoch: UInt64 {
        currentCancelEpoch()
    }

    var hasPendingRestartForTesting: Bool {
        performOnQueueSync { pendingRestartWork != nil && pendingRestartWork?.isCancelled == false }
    }

    var hasPendingSilentStartForTesting: Bool {
        performOnQueueSync { silentStartWork != nil && silentStartWork?.isCancelled == false }
    }

    var hasPendingMissingInputDebounceForTesting: Bool {
        performOnQueueSync { missingInputDebounceWork != nil && missingInputDebounceWork?.isCancelled == false }
    }

    var hasInterruptionRetryArmedForTesting: Bool {
        performOnQueueSync { debugInterruptionRetryAction != nil || interruptionRetryTimer != nil }
    }

    @discardableResult
    func firePendingRestartForTesting() -> Bool {
        performOnQueueSync {
            guard let work = pendingRestartWork, !work.isCancelled else { return false }
            work.perform()
            return true
        }
    }

    @discardableResult
    func fireSilentStartForTesting() -> Bool {
        performOnQueueSync {
            guard let work = silentStartWork, !work.isCancelled else { return false }
            silentStartWork = nil
            work.perform()
            return true
        }
    }

    @discardableResult
    func fireMissingInputDebounceForTesting() -> Bool {
        performOnQueueSync {
            guard let work = missingInputDebounceWork, !work.isCancelled else { return false }
            work.perform()
            return true
        }
    }

    @discardableResult
    func fireMissingInputRetryForTesting() -> Bool {
        performOnQueueSync {
            guard let work = missingInputRetryWork, !work.isCancelled else { return false }
            work.perform()
            return true
        }
    }

    @discardableResult
    func fireInterruptionRetryForTesting() -> Bool {
        performOnQueueSync {
            guard let action = debugInterruptionRetryAction else { return false }
            action()
            return true
        }
    }
    #endif

    /// Collects one immutable diagnostics reading asynchronously on the capture queue so callers
    /// (especially the MainActor UI) never synchronously block behind audio-session or route work.
    public func readDiagnosticsAsync(
        _ completion: @escaping @Sendable (CaptureLiveDiagnosticsReading) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let reading = self.buildLiveDiagnosticsReadingLocked()
            completion(reading)
        }
    }

    /// Installs or clears interruption and session-snapshot observers asynchronously on the capture queue
    /// without blocking the caller if the capture queue is busy with hardware work.
    public func setDiagnosticsCallbacksAsync(
        onInterruption: (@MainActor @Sendable (InterruptionEvent) -> Void)?,
        onSessionSnapshot: (@MainActor @Sendable (AudioSessionSnapshot) -> Void)?
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self._onInterruption = onInterruption
            self._onSessionSnapshot = onSessionSnapshot
        }
    }

    private func buildLiveDiagnosticsReadingLocked() -> CaptureLiveDiagnosticsReading {
        let rtSnap = mic_rt_snapshot(rtState)
        var unitDiag = _audioUnitDiagnostics
        if var diag = unitDiag {
            let totalSilent = rtSnap.silentOutputCallbackCount
            diag.silentOutputCallbackCount = totalSilent >= silentOutputCallbackCountAtUnitStart
                ? (totalSilent - silentOutputCallbackCountAtUnitStart)
                : 0
            diag.sessionSilentOutputCallbackCount = totalSilent
            unitDiag = diag
        }
        let vpSilentRender: Bool? = (_audioUnitDiagnostics?.useVoiceProcessing == true)
            ? _audioUnitDiagnostics?.silentOutputConfigured
            : nil
        return CaptureLiveDiagnosticsReading(
            levelDBFS: levelDBFS,
            currentInputDescription: sessionController.currentInputDescription,
            metrics: buildMetricsSnapshotLocked(),
            isSessionWanted: _wanted,
            voiceProcessingActive: _voiceProcessingActive,
            voiceProcessingSilentOutputRender: vpSilentRender,
            audioUnitDiagnostics: unitDiag,
            format: _format,
            latestSessionSnapshot: _latestSessionSnapshot,
            isOtherAudioPlaying: sessionController.isOtherAudioPlaying,
            restartCount: restartPolicy.actualUnitRestarts,
            scheduledRetryCount: restartPolicy.scheduledRetries,
            cancelledRetryCount: restartPolicy.cancelledRetries,
            successfulRecoveryCount: restartPolicy.successfulRecoveries,
            mediaResetCount: _mediaResetCount,
            categoryGuardCount: _categoryGuardCount,
            categoryRepairSuccessCount: _categoryRepairSuccessCount,
            categoryRepairFailureCount: _categoryRepairFailureCount,
            categoryRepairSuppressedCount: _categoryRepairSuppressedCount,
            lastCategoryRepairError: _lastCategoryRepairError,
            preferredInputGuardSuppressedCount: sessionController.preferredInputSuppressedCount,
            lastActivationError: _lastActivationError
        )
    }

    // MARK: - Helpers

    private func performOnQueueSync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return try body()
        }
        return try queue.sync(execute: body)
    }

    private func nowNs() -> UInt64 {
        nowNsProvider()
    }

    private func nowSeconds() -> Double {
        Double(nowNs()) / 1_000_000_000.0
    }

    @discardableResult
    private func bumpCancelEpoch() -> UInt64 {
        cancelEpochLock.withLock { value in
            value &+= 1
            return value
        }
    }

    private func currentCancelEpoch() -> UInt64 {
        cancelEpochLock.withLock { $0 }
    }

    private func isCancelEpochCurrent(_ expected: UInt64) -> Bool {
        currentCancelEpoch() == expected
    }

    @discardableResult
    private func bumpStateDeliveryEpoch() -> UInt64 {
        stateDeliveryEpochLock.withLock { value in
            value &+= 1
            return value
        }
    }

    private func currentStateDeliveryEpoch() -> UInt64 {
        stateDeliveryEpochLock.withLock { $0 }
    }

    private func notifyInterruptionOnsetLocked() {
        interruptionGeneration &+= 1
        _onInterruptionOnset?(interruptionGeneration)
    }

    private func transitionStateLocked(_ newState: CaptureState) {
        guard _state != newState else { return }
        _state = newState
        switch newState {
        case .interrupted, .microphoneCoveredOrMuted, .needsUserStart:
            notifyInterruptionOnsetLocked()
        case .running:
            _onCaptureRecovered?(interruptionGeneration)
        default:
            break
        }
        let epoch = bumpStateDeliveryEpoch()
        if let onState = _onState {
            Task { @MainActor [weak self] in
                guard let self, self.currentStateDeliveryEpoch() == epoch else { return }
                onState(newState)
            }
        }
    }

    private func emitInterruptionLocked(_ event: InterruptionEvent, expectedCancel: UInt64) {
        if let onInterruption = _onInterruption {
            Task { @MainActor [weak self] in
                guard let self, self.isCancelEpochCurrent(expectedCancel) else { return }
                onInterruption(event)
            }
        }
    }

    private func recordSessionSnapshotLocked(trigger: String, expectedCancel: UInt64) {
        let snap = sessionController.snapshot(trigger: trigger)
        _latestSessionSnapshot = snap
        if let onSessionSnapshot = _onSessionSnapshot {
            Task { @MainActor [weak self] in
                guard let self, self.isCancelEpochCurrent(expectedCancel) else { return }
                onSessionSnapshot(snap)
            }
        }
    }

    private func notifyNeedsForegroundAndEndBackgroundTaskLocked(expectedCancel: UInt64) {
        guard let handler = _onNeedsForeground else {
            endBackgroundTask()
            return
        }
        beginBackgroundTask(name: "MicLinkNeedsForegroundNotify") { [weak self] granted in
            guard let self else { return }
            let scheduleAndNotify: @Sendable () -> Void = {
                guard self.isCancelEpochCurrent(expectedCancel) else {
                    if granted && !self._wanted {
                        self.endBackgroundTask()
                    }
                    return
                }
                if granted {
                    self.scheduleBackgroundTaskSafetyEndLocked()
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.isCancelEpochCurrent(expectedCancel) else {
                        self.endBackgroundTask()
                        return
                    }
                    handler { [weak self] in
                        self?.endBackgroundTask()
                    }
                }
            }
            if DispatchQueue.getSpecific(key: self.queueKey) != nil {
                scheduleAndNotify()
            } else {
                self.queue.async(execute: scheduleAndNotify)
            }
        }
    }

    private func notifyNeedsUserStartAndEndBackgroundTaskLocked(expectedCancel: UInt64) {
        guard let handler = _onNeedsUserStart else {
            endBackgroundTask()
            return
        }
        beginBackgroundTask(name: "MicLinkNeedsUserStartNotify") { [weak self] granted in
            guard let self else { return }
            let scheduleAndNotify: @Sendable () -> Void = {
                guard self.isCancelEpochCurrent(expectedCancel) else {
                    if granted && !self._wanted {
                        self.endBackgroundTask()
                    }
                    return
                }
                if granted {
                    self.scheduleBackgroundTaskSafetyEndLocked()
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.isCancelEpochCurrent(expectedCancel) else {
                        self.endBackgroundTask()
                        return
                    }
                    handler { [weak self] in
                        self?.endBackgroundTask()
                    }
                }
            }
            if DispatchQueue.getSpecific(key: self.queueKey) != nil {
                scheduleAndNotify()
            } else {
                self.queue.async(execute: scheduleAndNotify)
            }
        }
    }

    private func scheduleBackgroundTaskSafetyEndLocked() {
        backgroundTaskFallbackWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.backgroundTaskFallbackWork = nil
            self?.backgroundTaskController.end()
        }
        backgroundTaskFallbackWork = work
        queue.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    private func cancelPendingBackgroundTransitionLocked() {
        backgroundTransitionToken &+= 1
        pendingBackgroundStopToken = nil
        pendingBackgroundAction = nil
        pendingBackgroundActionRunsWithoutGrant = false
    }

    private func replacePendingBackgroundActionLocked(_ action: @escaping @Sendable () -> Void) -> Bool {
        guard pendingBackgroundStopToken != nil else { return false }
        pendingBackgroundAction = action
        pendingBackgroundActionRunsWithoutGrant = false
        return true
    }

    /// `runner.isActive` only says that a unit object exists. iOS stops the unit on an interruption
    /// without removing it, so "still running" means that callbacks arrived within the stall limit.
    private func isUnitDeliveringLocked() -> Bool {
        guard runner.isActive else { return false }
        let snap = mic_rt_snapshot(rtState)
        guard snap.callbackCount > callbackCountAtUnitStart,
              snap.lastCallbackNs != 0,
              snap.lastCallbackNs >= unitStartedNs else { return false }
        return !restartPolicy.isStalled(
            lastCallbackAt: Double(snap.lastCallbackNs) / 1_000_000_000.0,
            now: nowSeconds()
        )
    }

    private func beginBackgroundTaskBeforeStoppingLocked(
        name: String,
        expectedCancel: UInt64,
        systemStoppedUnit: Bool = false,
        action: @escaping @Sendable () -> Void
    ) {
        backgroundTransitionToken &+= 1
        let token = backgroundTransitionToken
        pendingBackgroundStopToken = token
        pendingBackgroundAction = action
        pendingBackgroundActionRunsWithoutGrant = systemStoppedUnit

        let continueOnQueue: @Sendable (Bool) -> Void = { [weak self] granted in
            guard let self else { return }
            guard self.pendingBackgroundStopToken == token else {
                if granted && !self._wanted {
                    self.endBackgroundTask()
                }
                return
            }
            let pendingAction = self.pendingBackgroundAction
            let runsWithoutGrant = self.pendingBackgroundActionRunsWithoutGrant
            self.pendingBackgroundStopToken = nil
            self.pendingBackgroundAction = nil
            self.pendingBackgroundActionRunsWithoutGrant = false
            guard self._wanted,
                  self.isCancelEpochCurrent(expectedCancel),
                  !(self._backgroundRefusalLatched && !self._isAppActive) else {
                if granted && !self._wanted {
                    self.endBackgroundTask()
                }
                return
            }
            if !granted && !runsWithoutGrant && self.isUnitDeliveringLocked() {
                return
            }
            pendingAction?()
        }

        beginBackgroundTask(name: name) { [weak self] granted in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.queueKey) != nil {
                continueOnQueue(granted)
            } else {
                self.queue.async {
                    continueOnQueue(granted)
                }
            }
        }
    }

    private func beginBackgroundTask(name: String, completion: @escaping @Sendable (Bool) -> Void = { _ in }) {
        backgroundTaskController.begin(
            name: name,
            expirationHandler: { [weak self] in
                self?.queue.async {
                    self?.backgroundTaskFallbackWork?.cancel()
                    self?.backgroundTaskFallbackWork = nil
                }
            },
            completion: completion
        )
    }

    private func endBackgroundTask() {
        backgroundTaskFallbackWork?.cancel()
        backgroundTaskFallbackWork = nil
        backgroundTaskController.end()
    }
}

/// Immutable single-snapshot bundle of all capture diagnostics read in one pass on the capture queue,
/// enabling asynchronous MainActor delivery without synchronous capture-queue blocking.
public struct CaptureLiveDiagnosticsReading: Sendable {
    public let levelDBFS: Float
    public let currentInputDescription: String
    public let metrics: CaptureMetricsSnapshot
    public let isSessionWanted: Bool
    public let voiceProcessingActive: Bool
    public let voiceProcessingSilentOutputRender: Bool?
    public let audioUnitDiagnostics: AudioUnitDiagnostics?
    public let format: PCMFormat
    public let latestSessionSnapshot: AudioSessionSnapshot?
    public let isOtherAudioPlaying: Bool
    public let restartCount: Int
    public let scheduledRetryCount: Int
    public let cancelledRetryCount: Int
    public let successfulRecoveryCount: Int
    public let mediaResetCount: Int
    public let categoryGuardCount: Int
    public let categoryRepairSuccessCount: Int
    public let categoryRepairFailureCount: Int
    public let categoryRepairSuppressedCount: Int
    public let lastCategoryRepairError: String?
    public let preferredInputGuardSuppressedCount: Int
    public let lastActivationError: String?

    public init(
        levelDBFS: Float,
        currentInputDescription: String,
        metrics: CaptureMetricsSnapshot,
        isSessionWanted: Bool,
        voiceProcessingActive: Bool,
        voiceProcessingSilentOutputRender: Bool?,
        audioUnitDiagnostics: AudioUnitDiagnostics?,
        format: PCMFormat,
        latestSessionSnapshot: AudioSessionSnapshot?,
        isOtherAudioPlaying: Bool,
        restartCount: Int,
        scheduledRetryCount: Int,
        cancelledRetryCount: Int,
        successfulRecoveryCount: Int,
        mediaResetCount: Int,
        categoryGuardCount: Int,
        categoryRepairSuccessCount: Int,
        categoryRepairFailureCount: Int,
        categoryRepairSuppressedCount: Int,
        lastCategoryRepairError: String?,
        preferredInputGuardSuppressedCount: Int,
        lastActivationError: String?
    ) {
        self.levelDBFS = levelDBFS
        self.currentInputDescription = currentInputDescription
        self.metrics = metrics
        self.isSessionWanted = isSessionWanted
        self.voiceProcessingActive = voiceProcessingActive
        self.voiceProcessingSilentOutputRender = voiceProcessingSilentOutputRender
        self.audioUnitDiagnostics = audioUnitDiagnostics
        self.format = format
        self.latestSessionSnapshot = latestSessionSnapshot
        self.isOtherAudioPlaying = isOtherAudioPlaying
        self.restartCount = restartCount
        self.scheduledRetryCount = scheduledRetryCount
        self.cancelledRetryCount = cancelledRetryCount
        self.successfulRecoveryCount = successfulRecoveryCount
        self.mediaResetCount = mediaResetCount
        self.categoryGuardCount = categoryGuardCount
        self.categoryRepairSuccessCount = categoryRepairSuccessCount
        self.categoryRepairFailureCount = categoryRepairFailureCount
        self.categoryRepairSuppressedCount = categoryRepairSuppressedCount
        self.lastCategoryRepairError = lastCategoryRepairError
        self.preferredInputGuardSuppressedCount = preferredInputGuardSuppressedCount
        self.lastActivationError = lastActivationError
    }
}
