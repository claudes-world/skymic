// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation
import MicCapture
import MicLinkCore
import Observation
import UIKit

protocol CaptureControlling: AnyObject {
    var format: PCMFormat { get }
    var state: CaptureState { get }
    var onState: (@MainActor @Sendable (CaptureState) -> Void)? { get set }
    var onInterruption: (@MainActor @Sendable (InterruptionEvent) -> Void)? { get set }
    var onSessionSnapshot: (@MainActor @Sendable (AudioSessionSnapshot) -> Void)? { get set }
    var onNeedsForeground: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)? { get set }
    var onNeedsUserStart: (@MainActor @Sendable (@escaping @Sendable () -> Void) -> Void)? { get set }
    var muted: Bool { get set }
    var levelDBFS: Float { get }
    var voiceProcessingActive: Bool { get }
    var voiceProcessingSilentOutputRender: Bool? { get }
    var audioUnitDiagnostics: AudioUnitDiagnostics? { get }
    var restartCount: Int { get }
    var scheduledRetryCount: Int { get }
    var cancelledRetryCount: Int { get }
    var successfulRecoveryCount: Int { get }
    var mediaResetCount: Int { get }
    var categoryGuardCount: Int { get }
    var categoryRepairSuccessCount: Int { get }
    var categoryRepairFailureCount: Int { get }
    var categoryRepairSuppressedCount: Int { get }
    var lastCategoryRepairError: String? { get }
    var preferredInputGuardSuppressedCount: Int { get }
    var lastActivationError: String? { get }
    var latestSessionSnapshot: AudioSessionSnapshot? { get }
    var isSessionWanted: Bool { get }
    var currentInputDescription: String { get }
    var isOtherAudioPlaying: Bool { get }
    func currentMonotonicNs() -> UInt64
    func metricsSnapshot() -> CaptureMetricsSnapshot
    func markDidEnterBackground(at monotonicNs: UInt64?)
    func markWillEnterForeground(at monotonicNs: UInt64?)
    func setAppActive(_ active: Bool)
    func start(_ settings: CaptureSettings) throws
    func apply(_ settings: CaptureSettings)
    func retryNow()
    func stop()
}

extension MicrophoneCapture: CaptureControlling {}

@MainActor
@Observable
final class CaptureViewModel {
    private let capture: CaptureControlling
    private let store: DiagnosticsStore
    private let notifier: NotificationDelivering
    private let requestRecordPermission: @MainActor () async -> Bool
    private let isApplicationActive: @MainActor () -> Bool
    private let nowDate: () -> Date
    private let nowMonotonicNs: () -> UInt64

    private(set) var captureState: CaptureState = .off
    private(set) var muted: Bool = false
    private(set) var levelDBFS: Float = -120.0
    private(set) var voiceProcessingActive: Bool = false
    private(set) var inputSourceName: String = "Built-in Microphone"
    private(set) var snapshot: CaptureDiagnosticsSnapshot
    private(set) var pendingSessionSnapshot: CaptureDiagnosticsSnapshot?
    private(set) var copiedRecently: Bool = false
    private(set) var startupNotice: String?
    private(set) var lastPersistenceError: String?
    private(set) var hasPendingForegroundStart: Bool = false

    /// Pending preference for the next (or currently active) session.
    /// Changing this while stopped never alters the previous completed session's saved setting.
    var voiceProcessing: VoiceProcessing {
        didSet {
            guard voiceProcessing != oldValue else { return }
            store.saveVoiceProcessing(voiceProcessing)
            if hasActiveAttempt && isSessionActive {
                mutateActiveSessionSnapshot { $0.voiceProcessingSetting = voiceProcessing }
                capture.apply(CaptureSettings(voiceProcessing: voiceProcessing, bluetoothMic: false))
                if hasEstablishedSession {
                    persistSnapshot()
                }
            }
        }
    }

    /// Snapshot shown in the UI and copied by Copy Results: uses the pending run
    /// from the moment Start is tapped (including after zero-callback Stop/failure)
    /// until the first real audio callback promotes it to `snapshot`.
    var displayedSnapshot: CaptureDiagnosticsSnapshot {
        pendingSessionSnapshot ?? snapshot
    }

    var formattedElapsedTime: String {
        displayedSnapshot.formattedElapsedTime()
    }

    var isSessionActive: Bool {
        if hasPendingForegroundStart {
            return true
        }
        switch captureState {
        case .starting, .recovering, .running, .interrupted, .microphoneCoveredOrMuted:
            return true
        case .needsForeground, .noInputAvailable:
            return capture.isSessionWanted
        case .off, .permissionDenied, .needsUserStart, .hardwareFailure:
            return false
        }
    }

    var canStart: Bool {
        !isSessionActive
    }

    var statusText: String {
        if hasPendingForegroundStart {
            return "Waiting for Foreground"
        }
        return CaptureDiagnosticsSnapshot.stateDescription(captureState, muted: muted)
    }

    var verdict: CaptureVerdict {
        displayedSnapshot.verdict(isActive: isSessionActive)
    }

    /// Maps dBFS (-60 ... 0 dBFS) onto 0.0 ... 1.0 for the native level meter.
    var normalizedLevel: Double {
        guard isSessionActive, captureState == .running else { return 0 }
        let clamped = max(-60.0, min(0.0, Double(levelDBFS)))
        return (clamped + 60.0) / 60.0
    }

    var formattedLevelDBFS: String {
        guard isSessionActive, captureState == .running else { return "—" }
        if levelDBFS <= -100 {
            return "Silent"
        }
        return String(format: "%.0f dB", levelDBFS)
    }

    @ObservationIgnored private nonisolated(unsafe) var sessionTimer: DispatchSourceTimer?
    @ObservationIgnored private nonisolated(unsafe) var meterTimer: DispatchSourceTimer?
    @ObservationIgnored private nonisolated(unsafe) var startTask: Task<Void, Never>?
    #if DEBUG
    /// Opt-in test seam to prevent real 1 s / 0.1 s wall-clock timers from racing manual `runSessionTimerTickForTesting()` calls.
    @ObservationIgnored var debugDisableTimers: Bool = false

    func waitForStartTaskForTesting() async {
        await startTask?.value
    }
    #endif
    @ObservationIgnored private nonisolated(unsafe) var copyFeedbackTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var startGeneration: UInt64 = 0
    @ObservationIgnored private var pendingStartGeneration: UInt64?
    @ObservationIgnored private var persistenceTick: Int = 0
    @ObservationIgnored private var isInForeground: Bool = true
    @ObservationIgnored private var hasActiveAttempt: Bool = false
    @ObservationIgnored private var hasEstablishedSession: Bool = false
    @ObservationIgnored private var notificationAuthRequestedForSession: Bool = false

    // Monotonic tracking for accurate elapsed time, background intervals, and other-audio sampling.
    @ObservationIgnored private var sessionStartMonotonicNs: UInt64?
    @ObservationIgnored private var activeBackgroundIntervalIndex: Int?
    @ObservationIgnored private var activeBackgroundStartMonotonicNs: UInt64?
    @ObservationIgnored private var lastSyncedCallbackNs: UInt64?
    @ObservationIgnored private var lastSyncedRenderErrorCount: UInt64 = 0
    @ObservationIgnored private var otherAudioLastSampleMonotonicNs: UInt64?
    @ObservationIgnored private var otherAudioAbsenceStartMonotonicNs: UInt64?

    init(
        capture: CaptureControlling = MicrophoneCapture(),
        store: DiagnosticsStore = DiagnosticsStore(),
        notifier: NotificationDelivering = NotificationNotifier(),
        requestRecordPermission: @escaping @MainActor () async -> Bool = {
            if MicrophoneCapture.isSimulatorToneEnabled {
                return true
            }
            return await AVAudioApplication.requestRecordPermission()
        },
        isApplicationActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active },
        nowDate: @escaping () -> Date = { Date() },
        nowMonotonicNs: (() -> UInt64)? = nil,
        installLifecycleObservers: Bool = true
    ) {
        self.capture = capture
        self.store = store
        self.notifier = notifier
        self.requestRecordPermission = requestRecordPermission
        self.isApplicationActive = isApplicationActive
        self.nowDate = nowDate
        self.nowMonotonicNs = nowMonotonicNs ?? { capture.currentMonotonicNs() }

        let savedVP = store.loadVoiceProcessing()
        self.voiceProcessing = savedVP
        if let restored = store.loadRestoredSnapshot() {
            self.snapshot = restored
        } else {
            self.snapshot = CaptureDiagnosticsSnapshot(voiceProcessingSetting: savedVP)
        }

        self.isInForeground = isApplicationActive()
        self.inputSourceName = capture.currentInputDescription

        bindCaptureCallbacks()
        if installLifecycleObservers {
            self.installLifecycleObservers()
        }
    }

    /// Initializes a static snapshot view model for SwiftUI previews without touching audio hardware.
    init(previewSnapshot: CaptureDiagnosticsSnapshot, captureState: CaptureState = .off) {
        let fallbackCapture = MicrophoneCapture()
        self.capture = fallbackCapture
        self.store = DiagnosticsStore()
        self.notifier = NotificationNotifier()
        self.requestRecordPermission = { false }
        self.isApplicationActive = { true }
        self.nowDate = { Date() }
        self.nowMonotonicNs = { fallbackCapture.currentMonotonicNs() }
        self.voiceProcessing = previewSnapshot.voiceProcessingSetting
        self.snapshot = previewSnapshot
        self.captureState = captureState
        self.voiceProcessingActive = previewSnapshot.voiceProcessingActive
        self.muted = previewSnapshot.muted
    }

    deinit {
        startTask?.cancel()
        sessionTimer?.cancel()
        meterTimer?.cancel()
        copyFeedbackTask?.cancel()
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - User Actions

    func start() {
        guard canStart else { return }

        startGeneration &+= 1
        let expectedGen = startGeneration
        startTask?.cancel()
        hasPendingForegroundStart = false
        pendingStartGeneration = nil
        startupNotice = nil
        lastPersistenceError = nil

        let startTapTime = nowDate()
        pendingSessionSnapshot = CaptureDiagnosticsSnapshot(
            startedAt: startTapTime,
            endedAt: nil,
            lastUpdatedAt: startTapTime,
            elapsedSeconds: 0,
            wasActiveOnSave: true,
            endedBySystem: false,
            captureState: .starting,
            muted: false,
            voiceProcessingSetting: voiceProcessing,
            voiceProcessingActive: false,
            format: capture.format
        )

        captureState = .starting

        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await self.requestRecordPermission()
            guard !Task.isCancelled, self.startGeneration == expectedGen else { return }

            guard granted else {
                self.startTask = nil
                self.captureState = .permissionDenied
                self.startupNotice = "Microphone access is turned off. Allow access for SkyMic in Settings, then tap Start."
                self.finalizePendingAttemptWithoutAudio(state: .permissionDenied, error: self.startupNotice)
                return
            }

            // Recheck application active state on the main actor after async permission completes.
            if !self.isApplicationActive() {
                self.startTask = nil
                self.hasPendingForegroundStart = true
                self.pendingStartGeneration = expectedGen
                self.captureState = .starting
                self.startupNotice = "Permission granted while inactive. Capture will start as soon as SkyMic becomes active."
                return
            }

            self.performCaptureStart(expectedGen: expectedGen)
        }
    }

    func stop() {
        startGeneration &+= 1
        startTask?.cancel()
        startTask = nil
        hasPendingForegroundStart = false
        pendingStartGeneration = nil
        startupNotice = nil

        let wasActiveAttempt = hasActiveAttempt
        stopTimers()

        // Stop the audio unit FIRST so the final snapshot captures
        // the last callbacks and freezes any outstanding gap cleanly.
        capture.stop()
        notifier.clearNeedsForegroundNotification()

        muted = false
        capture.muted = false
        levelDBFS = -120.0
        captureState = .off

        if wasActiveAttempt {
            let now = nowDate()
            let metrics = capture.metricsSnapshot()
            promotePendingSessionIfReady(metrics: metrics)
            let stopMonoNs = metrics.nowNs
            finalizeOpenBackgroundInterval(at: stopMonoNs, date: now)
            syncMetrics(sampleOtherAudio: false, forcePersist: false, isFinalizing: true)

            if hasEstablishedSession {
                snapshot.endedAt = now
                snapshot.lastUpdatedAt = now
                snapshot.wasActiveOnSave = false
                snapshot.captureState = .off
                snapshot.muted = false
                snapshot.otherAudioPlayingNow = false
                persistSnapshot()
                hasEstablishedSession = false
            } else {
                finalizePendingAttemptWithoutAudio(state: .off, error: nil, at: now)
            }
            hasActiveAttempt = false
        } else if let pending = pendingSessionSnapshot, pending.endedAt == nil {
            finalizePendingAttemptWithoutAudio(state: .off, error: nil)
        }
    }

    func setMute(_ newMuted: Bool) {
        guard hasActiveAttempt && isSessionActive && !hasPendingForegroundStart else { return }
        muted = newMuted
        capture.muted = muted
        let now = nowDate()
        mutateActiveSessionSnapshot { target in
            target.muted = muted
            if muted {
                target.wasMutedDuringSession = true
            }
            target.lastUpdatedAt = now
        }
        if hasEstablishedSession {
            persistSnapshot()
        }
    }

    func copyResults() {
        if hasActiveAttempt && isSessionActive {
            syncMetrics(sampleOtherAudio: false, forcePersist: true)
        }
        UIPasteboard.general.string = displayedSnapshot.formattedReport()
        copiedRecently = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.copiedRecently = false
        }
    }

    // MARK: - Lifecycle event handlers (internal for deterministic testing)

    func handleDidBecomeActive() {
        isInForeground = true
        capture.setAppActive(true)

        // Close any active background interval if willEnterForeground did not fire first.
        if hasActiveAttempt && activeBackgroundIntervalIndex != nil {
            finalizeOpenBackgroundInterval(at: nowMonotonicNs(), date: nowDate())
            if hasEstablishedSession {
                persistSnapshot()
            }
        }

        // Execute a pending Start once the app returns to active state.
        if hasPendingForegroundStart, let expectedGen = pendingStartGeneration, expectedGen == startGeneration {
            hasPendingForegroundStart = false
            pendingStartGeneration = nil
            startupNotice = nil
            performCaptureStart(expectedGen: expectedGen)
            return
        }

        if hasActiveAttempt && isSessionActive {
            syncMetrics(sampleOtherAudio: false, forcePersist: false)
            startMeterTimer()
        }
    }

    func handleWillEnterForeground() {
        isInForeground = true
        if hasActiveAttempt && activeBackgroundIntervalIndex != nil {
            finalizeOpenBackgroundInterval(at: nowMonotonicNs(), date: nowDate())
            syncMetrics(sampleOtherAudio: false, forcePersist: true)
        }
    }

    func handleWillResignActive() {
        isInForeground = false
        stopMeterTimer()
        if hasActiveAttempt && isSessionActive {
            syncMetrics(sampleOtherAudio: false, forcePersist: true)
        }
    }

    func handleDidEnterBackground() {
        isInForeground = false
        stopMeterTimer()
        guard hasActiveAttempt && isSessionActive else { return }

        let now = nowDate()
        let bgStartNs = nowMonotonicNs()

        if activeBackgroundIntervalIndex == nil {
            capture.markDidEnterBackground(at: bgStartNs)
            let metrics = capture.metricsSnapshot()
            let offset = monotonicOffsetSeconds(at: bgStartNs)
            var appendedIndex: Int?
            mutateActiveSessionSnapshot { target in
                target.appendBackgroundEvent(
                    BackgroundTransitionEvent(
                        timestamp: now,
                        monotonicOffsetSeconds: offset,
                        kind: .enteredBackground,
                        callbackCount: metrics.callbackCount,
                        renderedAudioSeconds: metrics.renderedAudioSeconds
                    )
                )
                let interval = BackgroundIntervalRecord(
                    startedAt: now,
                    endedAt: nil,
                    startMonotonicOffsetSeconds: offset,
                    endMonotonicOffsetSeconds: nil,
                    durationSeconds: 0,
                    startCallbackCount: metrics.callbackCount,
                    endCallbackCount: metrics.callbackCount,
                    callbackCount: 0,
                    renderedAudioSeconds: 0,
                    longestGapSeconds: 0,
                    gapsOverOneSecond: 0,
                    exactZeroUnmutedSeconds: 0,
                    longestExactZeroRunSeconds: 0,
                    exactZeroRunsOverOneSecond: 0
                )
                target.backgroundIntervals.append(interval)
                appendedIndex = target.backgroundIntervals.count - 1
            }
            activeBackgroundIntervalIndex = appendedIndex
            activeBackgroundStartMonotonicNs = bgStartNs
        }

        syncMetrics(sampleOtherAudio: false, forcePersist: true)
    }

    func handleWillTerminate() {
        if hasActiveAttempt && isSessionActive {
            syncMetrics(sampleOtherAudio: false, forcePersist: true)
        }
    }

    func runSessionTimerTickForTesting() {
        guard hasActiveAttempt && isSessionActive else { return }
        persistenceTick += 1
        syncMetrics(sampleOtherAudio: true, forcePersist: persistenceTick % 5 == 0)
    }

    // MARK: - Private startup & persistence

    private func performCaptureStart(expectedGen: UInt64) {
        guard startGeneration == expectedGen else { return }

        notifier.clearNeedsForegroundNotification()
        capture.setAppActive(isApplicationActive())
        capture.muted = false

        do {
            try capture.start(CaptureSettings(voiceProcessing: voiceProcessing, bluetoothMic: false))
            guard !Task.isCancelled, startGeneration == expectedGen else {
                capture.stop()
                return
            }

            // Preserve the previous completed snapshot until the first real audio callback
            // of the new session arrives; store pending-run diagnostics separately until then.
            let now = nowDate()
            let startNs = capture.metricsSnapshot().sessionStartNs ?? nowMonotonicNs()

            startTask = nil
            hasActiveAttempt = true
            hasEstablishedSession = false
            notificationAuthRequestedForSession = false
            sessionStartMonotonicNs = startNs
            activeBackgroundIntervalIndex = nil
            activeBackgroundStartMonotonicNs = nil
            lastSyncedCallbackNs = nil
            lastSyncedRenderErrorCount = 0
            otherAudioLastSampleMonotonicNs = nil
            otherAudioAbsenceStartMonotonicNs = nil
            muted = false
            levelDBFS = -120.0
            persistenceTick = 0
            startupNotice = nil
            lastPersistenceError = nil

            pendingSessionSnapshot = CaptureDiagnosticsSnapshot(
                startedAt: now,
                endedAt: nil,
                lastUpdatedAt: now,
                elapsedSeconds: 0,
                wasActiveOnSave: true,
                endedBySystem: false,
                captureState: capture.state,
                muted: false,
                voiceProcessingSetting: voiceProcessing,
                voiceProcessingActive: capture.voiceProcessingActive,
                voiceProcessingSilentOutputRender: capture.voiceProcessingSilentOutputRender,
                audioUnitDiagnostics: capture.audioUnitDiagnostics,
                format: capture.format
            )

            captureState = capture.state
            voiceProcessingActive = capture.voiceProcessingActive
            inputSourceName = capture.currentInputDescription
            syncMetrics(sampleOtherAudio: true, forcePersist: true)
            startSessionTimer()
            if isInForeground {
                startMeterTimer()
            }
        } catch {
            guard !Task.isCancelled, startGeneration == expectedGen else { return }
            startTask = nil
            stopTimers()

            if let captureError = error as? MicrophoneCaptureError {
                switch captureError {
                case .foregroundRequired:
                    if !isApplicationActive() {
                        hasPendingForegroundStart = true
                        pendingStartGeneration = expectedGen
                        captureState = .starting
                        startupNotice = "Waiting for SkyMic to become active before starting capture."
                    } else {
                        captureState = .off
                        startupNotice = captureError.localizedDescription
                        finalizePendingAttemptWithoutAudio(state: .off, error: startupNotice)
                    }
                case .permissionDenied:
                    captureState = .permissionDenied
                    startupNotice = captureError.localizedDescription
                    finalizePendingAttemptWithoutAudio(state: .permissionDenied, error: startupNotice)
                case .noInputAvailable:
                    captureState = .noInputAvailable
                    startupNotice = captureError.localizedDescription
                    finalizePendingAttemptWithoutAudio(state: .noInputAvailable, error: startupNotice)
                case .realTimeAllocationFailed:
                    captureState = .hardwareFailure(captureError.localizedDescription)
                    startupNotice = captureError.localizedDescription
                    finalizePendingAttemptWithoutAudio(state: captureState, error: startupNotice)
                }
            } else {
                let failureState: CaptureState = capture.state != .off
                    ? capture.state
                    : .hardwareFailure(error.localizedDescription)
                captureState = failureState
                startupNotice = capture.lastActivationError ?? error.localizedDescription
                finalizePendingAttemptWithoutAudio(state: failureState, error: startupNotice)
            }
            // Do NOT overwrite previous completed `snapshot` on disk when Start fails.
        }
    }

    private func finalizePendingAttemptWithoutAudio(
        state: CaptureState,
        error: String?,
        at timestamp: Date? = nil
    ) {
        guard var pending = pendingSessionSnapshot else { return }
        let now = timestamp ?? nowDate()
        pending.endedAt = now
        pending.lastUpdatedAt = now
        pending.wasActiveOnSave = false
        pending.captureState = state
        pending.muted = false
        pending.otherAudioPlayingNow = false
        if let error, !error.isEmpty {
            pending.lastActivationError = error
        }
        pendingSessionSnapshot = pending
    }

    private func persistSnapshot() {
        if let error = store.saveSnapshot(snapshot) {
            lastPersistenceError = error.localizedDescription
            snapshot.lastPersistenceError = lastPersistenceError
        } else {
            lastPersistenceError = nil
            snapshot.lastPersistenceError = nil
        }
    }

    private func monotonicOffsetSeconds(at ns: UInt64) -> Double {
        guard let startNs = sessionStartMonotonicNs, ns >= startNs else { return 0 }
        return Double(ns - startNs) / 1_000_000_000.0
    }

    private func mutateActiveSessionSnapshot(_ body: (inout CaptureDiagnosticsSnapshot) -> Void) {
        if hasEstablishedSession {
            body(&snapshot)
        } else if var pending = pendingSessionSnapshot {
            body(&pending)
            pendingSessionSnapshot = pending
        }
    }

    @discardableResult
    private func promotePendingSessionIfReady(metrics: CaptureMetricsSnapshot) -> Bool {
        guard hasActiveAttempt, !hasEstablishedSession, metrics.callbackCount > 0 else {
            return false
        }
        if let pending = pendingSessionSnapshot {
            snapshot = pending
            pendingSessionSnapshot = nil
        }
        hasEstablishedSession = true
        return true
    }

    private func updateOpenBackgroundInterval(
        in target: inout CaptureDiagnosticsSnapshot,
        from metrics: CaptureMetricsSnapshot,
        nowNs: UInt64
    ) {
        guard let idx = activeBackgroundIntervalIndex,
              idx < target.backgroundIntervals.count,
              let startNs = activeBackgroundStartMonotonicNs else {
            return
        }

        let durationSec = nowNs >= startNs ? Double(nowNs - startNs) / 1_000_000_000.0 : 0
        target.backgroundIntervals[idx].durationSeconds = max(target.backgroundIntervals[idx].durationSeconds, durationSec)
        target.backgroundIntervals[idx].endCallbackCount = metrics.callbackCount
        let deltaCallbacks = metrics.callbackCount >= target.backgroundIntervals[idx].startCallbackCount
            ? (metrics.callbackCount - target.backgroundIntervals[idx].startCallbackCount)
            : 0
        target.backgroundIntervals[idx].callbackCount = deltaCallbacks

        if let bgRT = metrics.backgroundIntervalRT {
            target.backgroundIntervals[idx].callbackCount = bgRT.callbackCount
            target.backgroundIntervals[idx].renderedAudioSeconds = bgRT.renderedAudioSeconds
            target.backgroundIntervals[idx].mutedDurationSeconds = bgRT.mutedAudioSeconds
            target.backgroundIntervals[idx].longestGapSeconds = bgRT.longestGapSeconds
            target.backgroundIntervals[idx].gapsOverOneSecond = bgRT.gapsOverOneSecond
            target.backgroundIntervals[idx].exactZeroUnmutedSeconds = bgRT.exactZeroUnmutedSeconds
            target.backgroundIntervals[idx].longestExactZeroRunSeconds = bgRT.longestExactZeroRunSeconds
            target.backgroundIntervals[idx].exactZeroRunsOverOneSecond = bgRT.exactZeroRunsOverOneSecond
        } else if deltaCallbacks == 0 && durationSec > 0 {
            target.backgroundIntervals[idx].longestGapSeconds = max(target.backgroundIntervals[idx].longestGapSeconds, durationSec)
            if durationSec > GapStatistics.defaultGapThresholdSeconds {
                target.backgroundIntervals[idx].gapsOverOneSecond = max(target.backgroundIntervals[idx].gapsOverOneSecond, 1)
            }
        }
    }

    private func finalizeOpenBackgroundInterval(at endNs: UInt64, date: Date) {
        guard let idx = activeBackgroundIntervalIndex else {
            return
        }

        capture.markWillEnterForeground(at: endNs)
        let metrics = capture.metricsSnapshot()
        let endOffset = monotonicOffsetSeconds(at: endNs)
        mutateActiveSessionSnapshot { target in
            guard idx < target.backgroundIntervals.count else { return }
            updateOpenBackgroundInterval(in: &target, from: metrics, nowNs: endNs)
            target.backgroundIntervals[idx].endedAt = date
            target.backgroundIntervals[idx].endMonotonicOffsetSeconds = endOffset
            target.appendBackgroundEvent(
                BackgroundTransitionEvent(
                    timestamp: date,
                    monotonicOffsetSeconds: endOffset,
                    kind: .returnedToForeground,
                    callbackCount: metrics.callbackCount,
                    renderedAudioSeconds: metrics.renderedAudioSeconds
                )
            )
        }

        activeBackgroundIntervalIndex = nil
        activeBackgroundStartMonotonicNs = nil
    }

    // MARK: - Capture Callbacks & Timers

    private func bindCaptureCallbacks() {
        capture.onState = { [weak self] newState in
            guard let self else { return }
            self.captureState = newState
            self.voiceProcessingActive = self.capture.voiceProcessingActive
            self.inputSourceName = self.capture.currentInputDescription

            if newState == .running || newState == .off {
                self.notifier.clearNeedsForegroundNotification()
            }

            // Request notification permission separately AFTER capture is running,
            // never inside the critical microphone startup sequence.
            if newState == .running && self.hasActiveAttempt && !self.notificationAuthRequestedForSession {
                self.notificationAuthRequestedForSession = true
                self.notifier.requestAuthorizationIfNeeded()
            }

            guard self.hasActiveAttempt else { return }

            let now = self.nowDate()
            self.mutateActiveSessionSnapshot { target in
                target.captureState = newState
                target.voiceProcessingActive = self.voiceProcessingActive
                target.voiceProcessingSilentOutputRender = self.capture.voiceProcessingSilentOutputRender
                target.audioUnitDiagnostics = self.capture.audioUnitDiagnostics
                target.wasActiveOnSave = self.isSessionActive
                target.lastUpdatedAt = now
            }

            if newState != .running {
                self.levelDBFS = -120.0
            }

            if !self.isSessionActive {
                self.stopTimers()
                let metrics = self.capture.metricsSnapshot()
                self.promotePendingSessionIfReady(metrics: metrics)
                self.finalizeOpenBackgroundInterval(at: metrics.nowNs, date: now)
                self.mutateActiveSessionSnapshot { target in
                    target.endedAt = now
                    target.wasActiveOnSave = false
                    target.captureState = newState
                }
                self.syncMetrics(sampleOtherAudio: false, forcePersist: true, isFinalizing: true)
                if !self.hasEstablishedSession, let err = self.capture.lastActivationError, !err.isEmpty {
                    self.startupNotice = err
                }
                self.hasEstablishedSession = false
                self.hasActiveAttempt = false
            } else {
                self.syncMetrics(sampleOtherAudio: false, forcePersist: true)
            }
        }

        capture.onInterruption = { [weak self] event in
            guard let self, self.hasActiveAttempt else { return }
            let now = self.nowDate()
            self.mutateActiveSessionSnapshot { target in
                target.interruptions.append(event)
                target.lastUpdatedAt = now
            }
            if self.hasEstablishedSession {
                self.persistSnapshot()
            }
        }

        capture.onSessionSnapshot = { [weak self] sessionSnap in
            guard let self, self.hasActiveAttempt else { return }
            let now = self.nowDate()
            self.mutateActiveSessionSnapshot { target in
                target.appendSessionSnapshot(sessionSnap)
                target.lastUpdatedAt = now
            }
            if self.hasEstablishedSession {
                self.persistSnapshot()
            }
        }

        capture.onNeedsForeground = { [weak self] completion in
            guard let self else {
                completion()
                return
            }
            if self.hasEstablishedSession {
                self.syncMetrics(sampleOtherAudio: false, forcePersist: true)
            }
            self.notifier.notifyNeedsForeground {
                completion()
            }
        }

        capture.onNeedsUserStart = { [weak self] completion in
            guard let self else {
                completion()
                return
            }
            if self.hasEstablishedSession {
                self.syncMetrics(sampleOtherAudio: false, forcePersist: true)
            }
            self.notifier.notifyNeedsUserStart {
                completion()
            }
        }
    }

    private func startSessionTimer() {
        sessionTimer?.cancel()
        #if DEBUG
        if debugDisableTimers {
            sessionTimer = nil
            return
        }
        #endif
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, self.hasActiveAttempt && self.isSessionActive else { return }
            self.persistenceTick += 1
            self.syncMetrics(sampleOtherAudio: true, forcePersist: self.persistenceTick % 5 == 0)
        }
        timer.resume()
        sessionTimer = timer
    }

    private func startMeterTimer() {
        meterTimer?.cancel()
        #if DEBUG
        if debugDisableTimers {
            meterTimer = nil
            return
        }
        #endif
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 0.1, leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            guard let self, self.isSessionActive else { return }
            if self.captureState == .running {
                self.levelDBFS = self.capture.levelDBFS
            } else {
                self.levelDBFS = -120.0
            }
        }
        timer.resume()
        meterTimer = timer
    }

    private func stopMeterTimer() {
        meterTimer?.cancel()
        meterTimer = nil
    }

    private func stopTimers() {
        sessionTimer?.cancel()
        sessionTimer = nil
        stopMeterTimer()
    }

    private func syncMetrics(sampleOtherAudio: Bool, forcePersist: Bool, isFinalizing: Bool = false) {
        guard hasActiveAttempt else { return }

        let now = nowDate()
        let metrics = capture.metricsSnapshot()
        let justPromoted = promotePendingSessionIfReady(metrics: metrics)
        guard var target = hasEstablishedSession ? snapshot : pendingSessionSnapshot else { return }

        let evalNs = metrics.nowNs
        let restarts = capture.restartCount
        let scheduledRetries = capture.scheduledRetryCount
        let cancelledRetries = capture.cancelledRetryCount
        let successfulRecoveries = capture.successfulRecoveryCount
        let mediaResets = capture.mediaResetCount
        let guardCount = capture.categoryGuardCount
        let repairSuccess = capture.categoryRepairSuccessCount
        let repairFailure = capture.categoryRepairFailureCount
        let repairSuppressed = capture.categoryRepairSuppressedCount
        let lastCatErr = capture.lastCategoryRepairError
        let suppressedCount = capture.preferredInputGuardSuppressedCount
        let vpActive = capture.voiceProcessingActive
        let vpSilentRender = capture.voiceProcessingSilentOutputRender
        let unitDiag = capture.audioUnitDiagnostics
        let format = capture.format
        let lastError = capture.lastActivationError

        let significantChange = metrics.gapsOverOneSecond != target.gapsOverOneSecond
            || metrics.silentInput.runsOverOneSecond != target.silentInput.runsOverOneSecond
            || metrics.renderErrorCount != target.renderErrorCount
            || metrics.oversizedBufferCount != target.oversizedBufferCount
            || metrics.lastRenderError != target.lastRenderError
            || restarts != target.restartCount
            || mediaResets != target.mediaResetCount
            || guardCount != target.categoryGuardCount
            || repairFailure != target.categoryRepairFailureCount
            || suppressedCount != target.preferredInputGuardSuppressedCount
            || vpActive != target.voiceProcessingActive
            || lastError != target.lastActivationError

        // Compute elapsed duration strictly from monotonic clock.
        if let startNs = sessionStartMonotonicNs, evalNs >= startNs {
            target.elapsedSeconds = max(target.elapsedSeconds, Double(evalNs - startNs) / 1_000_000_000.0)
        }

        target.lastUpdatedAt = now
        target.renderedAudioSeconds = metrics.renderedAudioSeconds
        target.mutedDurationSeconds = metrics.mutedAudioSeconds
        if metrics.mutedAudioSeconds > 0 || target.muted {
            target.wasMutedDuringSession = true
        }
        target.startupLatencySeconds = metrics.startupLatencySeconds
        target.timeSinceLastCallbackSeconds = metrics.timeSinceLastCallbackSeconds
        if let lastCbNs = metrics.lastCallbackNs, lastCbNs != lastSyncedCallbackNs {
            lastSyncedCallbackNs = lastCbNs
            let age = metrics.timeSinceLastCallbackSeconds ?? 0
            target.lastConfirmedCallbackAt = now.addingTimeInterval(-max(0, age))
        }

        target.format = format
        target.voiceProcessingActive = vpActive
        target.voiceProcessingSilentOutputRender = vpSilentRender
        target.audioUnitDiagnostics = unitDiag
        target.callbackCount = metrics.callbackCount
        target.longestGapSeconds = metrics.longestGapSeconds
        target.gapsOverOneSecond = metrics.gapsOverOneSecond
        target.callbackSizeSpread = metrics.callbackSizeSpread
        target.silentInput = metrics.silentInput

        target.renderErrorCount = metrics.renderErrorCount
        target.lastRenderError = metrics.lastRenderError
        if metrics.renderErrorCount > lastSyncedRenderErrorCount {
            lastSyncedRenderErrorCount = metrics.renderErrorCount
            if let errNs = metrics.lastRenderErrorNs, evalNs >= errNs {
                let errAge = Double(evalNs - errNs) / 1_000_000_000.0
                target.lastRenderErrorAt = now.addingTimeInterval(-errAge)
            } else {
                target.lastRenderErrorAt = now
            }
        }
        target.oversizedBufferCount = metrics.oversizedBufferCount
        target.lastRejectedFrameCount = metrics.lastRejectedFrameCount

        target.restartCount = restarts
        target.scheduledRetryCount = scheduledRetries
        target.cancelledRetryCount = cancelledRetries
        target.successfulRecoveryCount = successfulRecoveries
        target.mediaResetCount = mediaResets
        target.categoryGuardCount = guardCount
        target.categoryRepairSuccessCount = repairSuccess
        target.categoryRepairFailureCount = repairFailure
        target.categoryRepairSuppressedCount = repairSuppressed
        target.lastCategoryRepairError = lastCatErr
        target.preferredInputGuardSuppressedCount = suppressedCount
        target.lastActivationError = lastError
        target.wasActiveOnSave = !isFinalizing && isSessionActive

        updateOpenBackgroundInterval(in: &target, from: metrics, nowNs: evalNs)

        if target.latestSession == nil, let latest = capture.latestSessionSnapshot {
            target.appendSessionSnapshot(latest)
        }

        self.voiceProcessingActive = vpActive
        self.inputSourceName = capture.currentInputDescription

        let previousOtherAudioPlayingCount = target.otherAudioSampledPlayingCount
        let previousMissingCount = target.otherAudioMissingIntervalCount
        if sampleOtherAudio && !isFinalizing && isSessionActive {
            let playing = capture.isOtherAudioPlaying
            let sampleNs = nowMonotonicNs()
            let samplingGapSec: Double?
            if let prevNs = otherAudioLastSampleMonotonicNs, sampleNs >= prevNs {
                samplingGapSec = Double(sampleNs - prevNs) / 1_000_000_000.0
            } else {
                samplingGapSec = nil
            }

            let isMissingSamplingGap = (samplingGapSec ?? 0) > 1.5
            var currentAbsenceSec: Double = 0
            if playing {
                otherAudioAbsenceStartMonotonicNs = nil
            } else {
                if otherAudioAbsenceStartMonotonicNs == nil || isMissingSamplingGap {
                    // Accumulate observed absence only across actual negative observations;
                    // never count an unsampled interval as observed absence.
                    otherAudioAbsenceStartMonotonicNs = sampleNs
                }
                if let absStart = otherAudioAbsenceStartMonotonicNs, sampleNs >= absStart {
                    currentAbsenceSec = Double(sampleNs - absStart) / 1_000_000_000.0
                }
            }

            let expectedSamples = max(1, Int(target.elapsedSeconds.rounded(.down)) + 1)
            target.recordOtherAudioSample(
                isPlaying: playing,
                expectedSamples: expectedSamples,
                samplingGapSeconds: samplingGapSec,
                currentAbsenceSeconds: currentAbsenceSec
            )
            otherAudioLastSampleMonotonicNs = sampleNs
        }
        let otherAudioChanged = target.otherAudioSampledPlayingCount != previousOtherAudioPlayingCount
            || target.otherAudioMissingIntervalCount != previousMissingCount

        if hasEstablishedSession {
            snapshot = target
            if justPromoted || forcePersist || significantChange || otherAudioChanged {
                persistSnapshot()
            }
        } else {
            pendingSessionSnapshot = target
        }
    }

    private func installLifecycleObservers() {
        let center = NotificationCenter.default

        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWillEnterForeground()
            }
        })

        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidBecomeActive()
            }
        })

        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWillResignActive()
            }
        })

        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDidEnterBackground()
            }
        })

        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWillTerminate()
            }
        })
    }
}
