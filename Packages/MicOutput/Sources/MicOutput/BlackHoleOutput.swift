// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicOutputRT
import CoreAudio
import Foundation
import MicLinkCore
import os

private final class PullBox: @unchecked Sendable {
    let pull: PlayoutPull

    init(_ pull: @escaping PlayoutPull) {
        self.pull = pull
    }

    @inline(__always)
    func invoke(
        _ samples: UnsafeMutablePointer<Int16>,
        frames: Int,
        format: PCMFormat
    ) {
        #if DEBUG
        OutputResourceAccounting.shared.enterPullInvocation()
        defer { OutputResourceAccounting.shared.exitPullInvocation() }
        #endif
        pull(samples, frames, format)
    }
}

private let swiftOutputPullTrampoline: MicOutputRTPullTrampoline = { context, samples, frameCount, sampleRate, channels in
    let box = Unmanaged<PullBox>.fromOpaque(context).takeUnretainedValue()
    box.invoke(
        samples,
        frames: Int(frameCount),
        format: PCMFormat(sampleRate: sampleRate, channels: Int(channels))
    )
}

/// Reference-counted lifetime guard for `MicOutputRTStateRef`.
/// Keeping this in a separate box allows `BlackHoleOutput.deinit` to return immediately
/// even if a background `openUnit` or `unit.start()` call is still blocked inside Core Audio
/// (e.g. waiting on an unanswered macOS permission prompt), freeing the C state only after
/// that call exits and disposes any orphaned unit.
private final class RTStateBox: @unchecked Sendable {
    let raw: MicOutputRTStateRef

    init(
        sampleRate: Double,
        channels: Int32,
        drainCapacityFrames: UInt32,
        trampoline: MicOutputRTPullTrampoline
    ) {
        guard let state = mic_output_rt_state_create(
            sampleRate,
            channels,
            drainCapacityFrames,
            trampoline
        ) else {
            fatalError("Failed to allocate CMicOutputRT state")
        }
        self.raw = state
    }

    var sendableRef: SendableRTStateRef {
        SendableRTStateRef(raw: raw)
    }

    deinit {
        let oldPtr = mic_output_rt_replace_pull(raw, nil)
        if let oldPtr {
            Unmanaged<PullBox>.fromOpaque(oldPtr).release()
        }
        mic_output_rt_state_destroy(raw)
    }
}

public struct OutputMetricsSnapshot: Equatable, Sendable {
    public let callbackCount: UInt64
    public let drainCallbackCount: UInt64
    public let totalFramesRendered: UInt64
    public let totalFramesDrained: UInt64
    public let longestGapSeconds: Double
    public let lastGapSeconds: Double
    public let longestCallbackDurationSeconds: Double
    public let lastCallbackDurationSeconds: Double
    public let renderErrorCount: UInt64
    public let lastRenderError: OSStatus
    public let levelDBFS: Float
    public let deviceSampleRate: Double
    public let deviceBufferFrames: UInt32
    public let boundDeviceID: UInt32
    public let boundDeviceUID: String?
    public let rebuildCount: UInt64
}

public final class BlackHoleOutput: LoopbackOutput, @unchecked Sendable {
    public static let requiredDeviceUID = "BlackHole2ch_UID"
    public static let clientFormat = PCMFormat(sampleRate: 48_000, channels: 2)
    public static let drainIntervalMs: Int = 10
    public static let drainFramesPerTick: UInt32 = 480
    public static let drainTiming = StreamTiming(
        clientFormat,
        buffer: Double(drainFramesPerTick) / clientFormat.sampleRate,
        latency: 0.0
    )

    // MARK: - Serialized State Machine Types

    internal enum TestingPublishedNotification: Sendable {
        case state(token: UInt64, state: OutputState, publishedNs: UInt64)
        case deviceReturned(enqueuedNs: UInt64)
    }

    internal struct TestingStateSnapshot: Equatable, Sendable {
        let state: OutputState
        let notifiedToken: UInt64?
        let notifiedState: OutputState?
        let phaseToken: UInt64?
        let pendingRunningConfirmationToken: UInt64?
        let deferredConfirmationHasPendingEvent: Bool
        let capturedNs: UInt64
    }

    private enum Notification: Sendable {
        case state(UInt64, OutputState, publishedNs: UInt64)
        case deviceReturned(enqueuedNs: UInt64)
    }

    private struct DeviceMetadata: Sendable {
        var sampleRate: Double = 0
        var bufferFrames: UInt32 = 0
        var boundDeviceID: UInt32 = UInt32(kAudioObjectUnknown)
        var boundDeviceUID: String? = nil
        var rebuildCount: UInt64 = 0

        mutating func clearDevice() {
            sampleRate = 0
            bufferFrames = 0
            boundDeviceID = UInt32(kAudioObjectUnknown)
            boundDeviceUID = nil
        }
    }

    private struct UnitToStop: @unchecked Sendable {
        let unit: any OutputUnitHandle
        let descriptor: AudioDeviceDescriptor
        let emitWillStop: Bool
    }

    private enum ControlAction: @unchecked Sendable {
        case stop(token: UInt64, unitToStop: UnitToStop?)
        case start(token: UInt64, unitToStop: UnitToStop?)
    }

    private struct QueuedBackendEvent: Sendable {
        let event: BackendEvent
        let generation: UInt64
    }

    private enum ControlItem: @unchecked Sendable {
        case action(ControlAction)
        case backendEvent(QueuedBackendEvent)
    }

    private enum PendingAttempt: Sendable {
        case command(token: UInt64)
        case rebuild(token: UInt64)

        var token: UInt64 {
            switch self {
            case .command(let t), .rebuild(let t):
                return t
            }
        }

        var isRebuild: Bool {
            if case .rebuild = self { return true }
            return false
        }
    }

    private enum AttemptStage: Sendable {
        case queued
        case opening
        case starting
        case committing
    }

    private struct Attempt: @unchecked Sendable {
        let id: UInt64
        let token: UInt64
        let isRebuild: Bool
        let eventGeneration: UInt64
        let serviceGeneration: UInt64
        var stage: AttemptStage = .queued
        var descriptor: AudioDeviceDescriptor? = nil
        var willStartEmitted: Bool = false
    }

    private struct ActiveDevice: @unchecked Sendable {
        let attemptID: UInt64
        var token: UInt64
        var eventGeneration: UInt64
        let unit: any OutputUnitHandle
        let descriptor: AudioDeviceDescriptor
    }

    private enum Phase: @unchecked Sendable {
        case stopped
        case starting(token: UInt64)
        case running(ActiveDevice)
        case deviceMissing(token: UInt64)
        case failed(token: UInt64, reason: String)
    }

    private enum WorkerCompletion: @unchecked Sendable {
        case readyToCommit(unit: any OutputUnitHandle, descriptor: AudioDeviceDescriptor)
        case cancelled
        case eventInterrupted
        case needsRebuild
        case deviceMissing(descriptor: AudioDeviceDescriptor?, checkImmediateReturn: Bool)
        case failed(reason: String, descriptor: AudioDeviceDescriptor?)
    }

    /// Single source of truth for command acceptance, attempt identity, event generation,
    /// lifecycle phase, published state, metadata, and ordered notification delivery.
    /// NEVER held across backend I/O, `onStreamEvent`, `onState`, or `drainQueue.sync`.
    private struct Machine: @unchecked Sendable {
        var isTornDown: Bool = false

        var latestCommandToken: UInt64? = nil
        var wanted: Bool = false

        var phase: Phase = .stopped
        /// Currently valid attempt permitted to start hardware and commit `.running`.
        /// Cleared immediately (`nil`) on stop, newer command, device loss, service restart,
        /// or parameter change even while its worker is still blocked on `openQueue`.
        var activeAttempt: Attempt? = nil
        /// Non-nil while a worker is executing on `openQueue` (until completion finishes on `controlQueue`).
        /// Enforces strict single-worker serialization independently of `activeAttempt`.
        var runningWorkerAttemptID: UInt64? = nil
        var pendingAttempt: PendingAttempt? = nil

        var pendingItems: [ControlItem] = []
        var controlDrainScheduled: Bool = false

        /// Monotonically incremented under `machineLock` at the instant any external
        /// `BackendEvent` is received. Every commit compares attempt ID and this generation.
        var eventGeneration: UInt64 = 0
        var serviceGeneration: UInt64 = 0
        var nextAttemptID: UInt64 = 1
        var lastKnownDeviceDescriptor: AudioDeviceDescriptor? = nil
        var hasStartedOnDeviceSinceStop: Bool = false
        var shouldResetStatsOnNextStart: Bool = true

        /// When `setRunning(true, token:)` updates a running unit's token while an external
        /// event is pending (`eventGeneration != active.eventGeneration`), defer publishing
        /// `(token, .running)` until pending events finish and confirm `active` survived.
        var pendingRunningConfirmationToken: UInt64? = nil

        var reportedState: OutputState = .stopped
        var timing: StreamTiming = BlackHoleOutput.drainTiming
        var metadata: DeviceMetadata = DeviceMetadata()

        var lastNotifiedToken: UInt64? = nil
        var lastNotifiedState: OutputState? = nil
        var pendingNotifications: [Notification] = []
        var drainingNotifications: Bool = false

        var onState: (@Sendable (UInt64, OutputState) -> Void)?
        var onStreamEvent: (@Sendable (StreamEvent) -> Void)?
        var onDeviceReturned: (@Sendable () -> Void)?

        // Internal deterministic test hooks (nil in production).
        var testingBeforeBeginRebuildHook: (@Sendable () -> Void)? = nil
        var testingOnWorkerBegin: (@Sendable (UInt64) -> Void)? = nil
        var testingOnWorkerEnd: (@Sendable (UInt64) -> Void)? = nil
        var testingOnDeinitCompleted: (@Sendable () -> Void)? = nil
        var testingOnPublishedNotification: (@Sendable (TestingPublishedNotification) -> Void)? = nil
        var testingOnCommandAccepted: (@Sendable (UInt64, Bool) -> Void)? = nil
        var testingOnDeinitSnapshot: (@Sendable (TestingStateSnapshot) -> Void)? = nil
    }

    private let backend: any OutputBackend
    private let deviceWatch: DeviceWatch
    private let rtStateBox: RTStateBox
    private let drainIntervalMs: Int

    private struct SendableWorkerAttemptKey: @unchecked Sendable {
        let key = DispatchSpecificKey<UInt64>()
    }

    private static let workerAttemptKey = SendableWorkerAttemptKey()

    /// Non-nil strictly while executing inside a specific `openQueue` worker attempt,
    /// allowing tests to attribute backend discovery/liveness observations to the exact
    /// attempt that issued them (and never to `controlQueue` queries).
    internal static var testingCurrentWorkerAttemptID: UInt64? {
        DispatchQueue.getSpecific(key: workerAttemptKey.key)
    }

    /// Instance-unique key marking `controlQueue` (stays active through closure teardown/`deinit`)
    /// PLUS thread-ID ownership tracking (stays active across nested downstream queues like
    /// `PlayoutRouter.controlQueue.sync` inside `onStreamEvent`).
    private let controlQueueKey = DispatchSpecificKey<UInt8>()
    private let controlQueueOwnerLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    /// Serializes `mic_output_rt_replace_pull` swaps and `hasPull` visibility across threads
    /// without blocking on `controlQueue` (prevents AB-BA deadlock with `PlayoutRouter.controlQueue`).
    private let pullSwapLock = NSLock()
    private let pullStateLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    @inline(__always)
    private static func currentMachThreadID() -> UInt64 {
        UInt64(pthread_mach_thread_np(pthread_self()))
    }

    @inline(__always)
    private func isCurrentThreadControlQueueOwner() -> Bool {
        if DispatchQueue.getSpecific(key: controlQueueKey) != nil {
            return true
        }
        let tid = Self.currentMachThreadID()
        return controlQueueOwnerLock.withLock { $0 != 0 && $0 == tid }
    }

    private func runOnControlQueueOwned<T>(_ body: () -> T) -> T {
        let tid = Self.currentMachThreadID()
        let prev = controlQueueOwnerLock.withLock { owner -> UInt64 in
            let old = owner
            owner = tid
            return old
        }
        defer {
            controlQueueOwnerLock.withLock { $0 = prev }
        }
        return body()
    }

    /// Serial control queue for state-machine side effects, stream events, drain timer, and HAL events.
    /// NEVER runs blocking Core Audio open/start calls so commands, replacePull, and deinit never hang.
    private let controlQueue = DispatchQueue(
        label: "do.claude.skymic.micoutput.control",
        qos: .userInitiated
    )

    /// Serial worker queue for potentially blocking Core Audio find/open/start/dispose calls.
    /// Combined with `openWorkerBusy`, enforces zero overlapping open attempts.
    private let openQueue = DispatchQueue(
        label: "do.claude.skymic.micoutput.open",
        qos: .userInitiated
    )

    /// Serial queue for delivering `onState` and `onDeviceReturned` strictly in order without holding locks.
    private let callbackQueue = DispatchQueue(
        label: "do.claude.skymic.micoutput.callbacks",
        qos: .userInitiated
    )

    /// Serial queue for the 10 ms real-time-rate drain timer when no device is rendering.
    private let drainQueue = DispatchQueue(
        label: "do.claude.skymic.micoutput.drain",
        qos: .userInteractive
    )

    private let machineLock = OSAllocatedUnfairLock<Machine>(initialState: Machine())

    // Owned exclusively by `controlQueue`.
    private var isDraining: Bool = false
    private var drainTimer: DispatchSourceTimer?
    private var nextDrainGeneration: UInt64 = 1
    private var systemListenersInstalled: Bool = false
    private var suppressDrainForCommit: Bool = false

    public convenience init() {
        self.init(
            backend: CoreAudioOutputBackend(),
            drainIntervalMs: Self.drainIntervalMs
        )
    }

    internal init(
        backend: any OutputBackend,
        drainIntervalMs: Int = 10
    ) {
        self.backend = backend
        self.deviceWatch = DeviceWatch(backend: backend)
        self.drainIntervalMs = max(1, drainIntervalMs)
        self.rtStateBox = RTStateBox(
            sampleRate: Self.clientFormat.sampleRate,
            channels: Int32(Self.clientFormat.channels),
            drainCapacityFrames: 4096,
            trampoline: swiftOutputPullTrampoline
        )
        self.controlQueue.setSpecific(key: controlQueueKey, value: 1)
    }

    deinit {
        let rtRaw = rtStateBox.raw
        mic_output_rt_set_render_enabled(rtRaw, false)

        let onDeinitCompleted: (@Sendable () -> Void)? = machineLock.withLock { m in
            let deinitSnapshot = Self.makeTestingStateSnapshotLocked(m)
            m.testingOnDeinitSnapshot?(deinitSnapshot)
            m.testingOnDeinitSnapshot = nil
            m.testingOnCommandAccepted = nil

            let cb = m.testingOnDeinitCompleted
            m.testingOnDeinitCompleted = nil
            m.testingBeforeBeginRebuildHook = nil
            m.testingOnPublishedNotification = nil
            m.isTornDown = true
            m.wanted = false
            m.latestCommandToken = UInt64.max
            m.activeAttempt = nil
            m.pendingAttempt = nil
            m.pendingRunningConfirmationToken = nil
            m.onState = nil
            m.onStreamEvent = nil
            m.onDeviceReturned = nil
            m.pendingNotifications.removeAll()
            return cb
        }

        // If the owner dropped its last reference during a controlQueue callback (even through
        // nested downstream serial queues), execute teardown directly instead of trapping.
        if isCurrentThreadControlQueueOwner() {
            teardownOnControlQueue()
        } else {
            controlQueue.sync {
                runOnControlQueueOwned {
                    teardownOnControlQueue()
                }
            }
        }

        onDeinitCompleted?()
    }

    private func teardownOnControlQueue() {
        suppressDrainForCommit = false
        stopDrainTimerIfActiveOnControlQueue(emitWillStop: false)

        let unitsToStop: [UnitToStop] = machineLock.withLock { m in
            var units: [UnitToStop] = []

            if case .running(let active) = m.phase {
                units.append(
                    UnitToStop(
                        unit: active.unit,
                        descriptor: active.descriptor,
                        emitWillStop: false
                    )
                )
                m.phase = .stopped
            }

            for item in m.pendingItems {
                switch item {
                case .action(.stop(_, let maybeUnit)), .action(.start(_, let maybeUnit)):
                    if let unitToStop = maybeUnit {
                        units.append(unitToStop)
                    }
                case .backendEvent:
                    break
                }
            }
            m.pendingItems.removeAll()
            m.activeAttempt = nil
            m.pendingAttempt = nil
            m.pendingRunningConfirmationToken = nil

            m.metadata.clearDevice()
            return units
        }

        for item in unitsToStop {
            mic_output_rt_set_render_enabled(rtStateBox.raw, false)
            item.unit.stopAndDispose()
            mic_output_rt_wait_render_quiescent(rtStateBox.raw)
        }

        deviceWatch.close()

        removeSystemListenersOnControlQueue()

        swapPullLocked(nil)
    }

    // MARK: - LoopbackOutput & Diagnostics

    public var state: OutputState {
        machineLock.withLock { $0.reportedState }
    }

    public var timing: StreamTiming {
        machineLock.withLock { $0.timing }
    }

    public var levelDBFS: Float {
        mic_output_rt_level_dbfs(rtStateBox.raw)
    }

    public var onStreamEvent: (@Sendable (StreamEvent) -> Void)? {
        get { machineLock.withLock { $0.onStreamEvent } }
        set { machineLock.withLock { $0.onStreamEvent = newValue } }
    }

    public var onState: (@Sendable (UInt64, OutputState) -> Void)? {
        get { machineLock.withLock { $0.onState } }
        set { machineLock.withLock { $0.onState = newValue } }
    }

    /// Invoked when HAL notifications indicate `BlackHole2ch_UID` (or `coreaudiod`) came back
    /// while output is wanted and not currently running on a device.
    /// The receiver machine owns the retry timer and decides whether to issue a new `setRunning(true, token:)`.
    public var onDeviceReturned: (@Sendable () -> Void)? {
        get { machineLock.withLock { $0.onDeviceReturned } }
        set { machineLock.withLock { $0.onDeviceReturned = newValue } }
    }

    /// Atomically replaces the pull callback and returns only when the previous pull can no longer run.
    /// Never waits for `controlQueue`, eliminating any lock-order cycle with downstream routers
    /// (such as `PlayoutRouter`) that hold their own serial queue across `replacePull` and `onStreamEvent`.
    private func swapPullLocked(_ pull: PlayoutPull?) {
        pullSwapLock.lock()
        let wasInstalled = pullStateLock.withLock { $0 }
        if let pull {
            let newPtr = Unmanaged.passRetained(PullBox(pull)).toOpaque()
            let oldPtr = mic_output_rt_replace_pull(self.rtStateBox.raw, newPtr)
            if let oldPtr {
                Unmanaged<PullBox>.fromOpaque(oldPtr).release()
            }
            pullStateLock.withLock { $0 = true }
            #if DEBUG
            if !wasInstalled {
                OutputResourceAccounting.shared.pullInstalled()
            }
            #endif
        } else {
            pullStateLock.withLock { $0 = false }
            let oldPtr = mic_output_rt_replace_pull(self.rtStateBox.raw, nil)
            if let oldPtr {
                Unmanaged<PullBox>.fromOpaque(oldPtr).release()
            }
            #if DEBUG
            if wasInstalled {
                OutputResourceAccounting.shared.pullUninstalled()
            }
            #endif
        }
        pullSwapLock.unlock()
    }

    /// Unconditionally nonblocking with respect to `controlQueue`: completes the C pull swap and
    /// reader quiescence synchronously, then reconciles drain-timer state on `controlQueue`
    /// (inline if already running on `controlQueue`, otherwise asynchronously).
    public func replacePull(_ pull: PlayoutPull?) {
        swapPullLocked(pull)
        if isCurrentThreadControlQueueOwner() {
            syncDrainTimerOnControlQueue()
        } else {
            controlQueue.async { [weak self] in
                guard let self else { return }
                self.runOnControlQueueOwned {
                    self.syncDrainTimerOnControlQueue()
                }
            }
        }
    }

    /// Explicit synchronous standalone drain teardown: detaches the pull and waits for
    /// `controlQueue` to stop any active drain timer and deliver `.willStop`.
    /// Must NOT be called while holding a lock/queue acquired by `onStreamEvent`.
    public func detachPullAndWait() {
        swapPullLocked(nil)
        if isCurrentThreadControlQueueOwner() {
            syncDrainTimerOnControlQueue()
        } else {
            controlQueue.sync {
                runOnControlQueueOwned {
                    syncDrainTimerOnControlQueue()
                }
            }
        }
    }

    /// Serializes start/stop commands by strictly increasing `token` and returns immediately.
    /// Token acceptance and control-action submission happen atomically under `machineLock`,
    /// preserving exact acceptance order even under concurrent callers.
    public func setRunning(_ running: Bool, token: UInt64) {
        let shouldDispatch: Bool = machineLock.withLock { m in
            guard acceptCommandLocked(running: running, token: token, machine: &m) else {
                return false
            }
            return claimControlDrainLocked(&m)
        }
        if shouldDispatch {
            dispatchControlDrain()
        }
    }

    /// Stops output using `token` and waits for the control queue to quiesce any active device unit.
    /// Serialized atomically with `setRunning`, and never blocks on a stuck background `openUnit` or `unit.start()`.
    public func stopAndWait(token: UInt64) {
        let accepted: Bool = machineLock.withLock { m in
            acceptCommandLocked(running: false, token: token, machine: &m)
        }
        guard accepted else { return }

        if isCurrentThreadControlQueueOwner() {
            // Reentrant call from inside controlQueue (e.g., onStreamEvent):
            // command is already accepted and queued; avoid dispatch_sync trap.
            return
        }

        controlQueue.sync {
            runOnControlQueueOwned {
                drainControlQueue()
            }
        }
    }

    public func metricsSnapshot() -> OutputMetricsSnapshot {
        let rt = mic_output_rt_snapshot(rtStateBox.raw)
        let meta = machineLock.withLock { $0.metadata }
        return OutputMetricsSnapshot(
            callbackCount: rt.callbackCount,
            drainCallbackCount: rt.drainCallbackCount,
            totalFramesRendered: rt.totalFramesRendered,
            totalFramesDrained: rt.totalFramesDrained,
            longestGapSeconds: Double(rt.longestGapNs) / 1_000_000_000.0,
            lastGapSeconds: Double(rt.lastGapNs) / 1_000_000_000.0,
            longestCallbackDurationSeconds: Double(rt.longestCallbackDurationNs) / 1_000_000_000.0,
            lastCallbackDurationSeconds: Double(rt.lastCallbackDurationNs) / 1_000_000_000.0,
            renderErrorCount: rt.renderErrorCount,
            lastRenderError: rt.lastRenderError,
            levelDBFS: rt.levelDBFS,
            deviceSampleRate: meta.sampleRate,
            deviceBufferFrames: meta.bufferFrames,
            boundDeviceID: meta.boundDeviceID,
            boundDeviceUID: meta.boundDeviceUID,
            rebuildCount: meta.rebuildCount
        )
    }

    // Internal hooks for deterministic unit and stress tests.
    internal var testingRTState: MicOutputRTStateRef {
        rtStateBox.raw
    }

    internal var testingIsOpenWorkerBusy: Bool {
        machineLock.withLock { $0.runningWorkerAttemptID != nil }
    }

    internal var testingHasPendingAttempt: Bool {
        machineLock.withLock { $0.pendingAttempt != nil }
    }

    internal var testingIsQuiescent: Bool {
        machineLock.withLock { m in
            m.runningWorkerAttemptID == nil
                && m.pendingItems.isEmpty
                && !m.controlDrainScheduled
                && m.pendingRunningConfirmationToken == nil
                && m.pendingNotifications.isEmpty
                && !m.drainingNotifications
        }
    }

    internal var testingBeforeBeginRebuildHook: (@Sendable () -> Void)? {
        get { machineLock.withLock { $0.testingBeforeBeginRebuildHook } }
        set { machineLock.withLock { $0.testingBeforeBeginRebuildHook = newValue } }
    }

    internal var testingOnWorkerBegin: (@Sendable (UInt64) -> Void)? {
        get { machineLock.withLock { $0.testingOnWorkerBegin } }
        set { machineLock.withLock { $0.testingOnWorkerBegin = newValue } }
    }

    internal var testingOnWorkerEnd: (@Sendable (UInt64) -> Void)? {
        get { machineLock.withLock { $0.testingOnWorkerEnd } }
        set { machineLock.withLock { $0.testingOnWorkerEnd = newValue } }
    }

    internal var testingOnDeinitCompleted: (@Sendable () -> Void)? {
        get { machineLock.withLock { $0.testingOnDeinitCompleted } }
        set { machineLock.withLock { $0.testingOnDeinitCompleted = newValue } }
    }

    internal var testingOnPublishedNotification: (@Sendable (TestingPublishedNotification) -> Void)? {
        get { machineLock.withLock { $0.testingOnPublishedNotification } }
        set { machineLock.withLock { $0.testingOnPublishedNotification = newValue } }
    }

    internal var testingOnCommandAccepted: (@Sendable (UInt64, Bool) -> Void)? {
        get { machineLock.withLock { $0.testingOnCommandAccepted } }
        set { machineLock.withLock { $0.testingOnCommandAccepted = newValue } }
    }

    internal var testingOnDeinitSnapshot: (@Sendable (TestingStateSnapshot) -> Void)? {
        get { machineLock.withLock { $0.testingOnDeinitSnapshot } }
        set { machineLock.withLock { $0.testingOnDeinitSnapshot = newValue } }
    }

    internal func testingObserveBoundarySnapshot(_ observer: @Sendable (TestingStateSnapshot) -> Void) {
        machineLock.withLock { m in
            observer(Self.makeTestingStateSnapshotLocked(m))
        }
    }

    private static func makeTestingStateSnapshotLocked(_ m: Machine) -> TestingStateSnapshot {
        let phaseToken: UInt64?
        let deferredHasEvent: Bool
        switch m.phase {
        case .stopped:
            phaseToken = m.lastNotifiedToken
            deferredHasEvent = false
        case .starting(let t):
            phaseToken = t
            deferredHasEvent = false
        case .running(let active):
            phaseToken = active.token
            deferredHasEvent = (m.eventGeneration != active.eventGeneration) || !m.pendingItems.isEmpty
        case .deviceMissing(let t):
            phaseToken = t
            deferredHasEvent = false
        case .failed(let t, _):
            phaseToken = t
            deferredHasEvent = false
        }
        return TestingStateSnapshot(
            state: m.reportedState,
            notifiedToken: m.lastNotifiedToken,
            notifiedState: m.lastNotifiedState,
            phaseToken: phaseToken,
            pendingRunningConfirmationToken: m.pendingRunningConfirmationToken,
            deferredConfirmationHasPendingEvent: deferredHasEvent,
            capturedNs: DispatchTime.now().uptimeNanoseconds
        )
    }

    // MARK: - Command Acceptance (under machineLock)

    private func acceptCommandLocked(running: Bool, token: UInt64, machine m: inout Machine) -> Bool {
        guard !m.isTornDown else { return false }
        if let latest = m.latestCommandToken, token <= latest {
            return false
        }

        m.latestCommandToken = token
        m.wanted = running
        m.testingOnCommandAccepted?(token, running)

        if running {
            // Keep an already-running bound unit uninterrupted across grace periods / token updates.
            // If an external event has already arrived since this device committed (`eventGeneration`
            // changed or `pendingItems` is non-empty), do NOT prematurely publish `.running`:
            // update `active.token` and let `controlQueue` either rebuild/fail under `token` or
            // confirm `.running` once all pending events finish.
            if case .running(var active) = m.phase, m.activeAttempt == nil {
                active.token = token
                m.phase = .running(active)
                if m.eventGeneration == active.eventGeneration && m.pendingItems.isEmpty {
                    m.pendingRunningConfirmationToken = nil
                    publishStateLocked(token: token, state: .running, machine: &m)
                } else {
                    m.pendingRunningConfirmationToken = token
                }
                return true
            }

            // Invalidate any in-flight attempt immediately (worker will dispose on return;
            // `runningWorkerAttemptID` preserves single-worker serialization).
            m.activeAttempt = nil
            m.pendingAttempt = nil
            m.pendingRunningConfirmationToken = nil

            var unitToStop: UnitToStop? = nil
            if case .running(let active) = m.phase {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                unitToStop = UnitToStop(
                    unit: active.unit,
                    descriptor: active.descriptor,
                    emitWillStop: true
                )
            }

            m.phase = .starting(token: token)
            publishStateLocked(token: token, state: .starting, machine: &m)
            m.pendingItems.append(.action(.start(token: token, unitToStop: unitToStop)))
            return true
        } else {
            m.activeAttempt = nil
            m.pendingAttempt = nil
            m.pendingRunningConfirmationToken = nil

            var unitToStop: UnitToStop? = nil
            if case .running(let active) = m.phase {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                unitToStop = UnitToStop(
                    unit: active.unit,
                    descriptor: active.descriptor,
                    emitWillStop: true
                )
            }

            m.phase = .stopped
            m.hasStartedOnDeviceSinceStop = false
            m.shouldResetStatsOnNextStart = true
            m.lastKnownDeviceDescriptor = nil
            m.metadata.clearDevice()
            m.timing = Self.drainTiming
            publishStateLocked(token: token, state: .stopped, machine: &m)
            m.pendingItems.append(.action(.stop(token: token, unitToStop: unitToStop)))
            return true
        }
    }

    private func claimControlDrainLocked(_ m: inout Machine) -> Bool {
        guard !m.isTornDown, !m.controlDrainScheduled else { return false }
        m.controlDrainScheduled = true
        return true
    }

    private func dispatchControlDrain() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.runOnControlQueueOwned {
                self.drainControlQueue()
            }
        }
    }

    // MARK: - Serialized Control-Queue Driver

    private func drainPendingItemsOnControlQueue() {
        while true {
            let next: ControlItem? = machineLock.withLock { m in
                guard !m.isTornDown, !m.pendingItems.isEmpty else {
                    return nil
                }
                return m.pendingItems.removeFirst()
            }

            guard let item = next else { return }
            switch item {
            case .action(let action):
                executeControlActionOnControlQueue(action)
            case .backendEvent(let queued):
                handleBackendEventOnControlQueue(queued)
            }
        }
    }

    private func drainControlQueue() {
        while true {
            let next: ControlItem? = machineLock.withLock { m in
                guard !m.isTornDown else {
                    m.controlDrainScheduled = false
                    return nil
                }
                if !m.pendingItems.isEmpty {
                    return m.pendingItems.removeFirst()
                }
                // All pending commands and external events up to `m.eventGeneration` have now been
                // processed. If a `setRunning(true, token:)` updated a running device's token while
                // events were pending and that device survived, confirm `(token, .running)` now.
                if let confirmToken = m.pendingRunningConfirmationToken {
                    m.pendingRunningConfirmationToken = nil
                    if m.wanted,
                       m.latestCommandToken == confirmToken,
                       case .running(var active) = m.phase,
                       active.token == confirmToken {
                        active.eventGeneration = m.eventGeneration
                        m.phase = .running(active)
                        publishStateLocked(token: confirmToken, state: .running, machine: &m)
                    }
                }
                m.controlDrainScheduled = false
                return nil
            }

            guard let item = next else { return }
            switch item {
            case .action(let action):
                executeControlActionOnControlQueue(action)
            case .backendEvent(let queued):
                handleBackendEventOnControlQueue(queued)
            }
        }
    }

    private func executeControlActionOnControlQueue(_ action: ControlAction) {
        switch action {
        case .stop(let token, let unitToStop):
            if let item = unitToStop {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                item.unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                if item.emitWillStop {
                    emitStreamEvent(.willStop)
                }
            }

            let (stillStopped, shouldClearWatch): (Bool, Bool) = machineLock.withLock { m in
                let stopped = !m.isTornDown && !m.wanted && m.latestCommandToken == token
                let clearWatch = !m.wanted && m.activeAttempt == nil
                return (stopped, clearWatch)
            }
            if shouldClearWatch {
                deviceWatch.clear()
            }
            if stillStopped {
                removeSystemListenersOnControlQueue()
            }

            mic_output_rt_reset_gap_anchor(rtStateBox.raw)
            syncDrainTimerOnControlQueue()

        case .start(let token, let unitToStop):
            if let item = unitToStop {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                item.unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                if item.emitWillStop {
                    emitStreamEvent(.willStop)
                }
            }

            let shouldResetStats: Bool? = machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, m.latestCommandToken == token else {
                    return nil
                }
                let reset = m.shouldResetStatsOnNextStart
                if reset {
                    m.shouldResetStatsOnNextStart = false
                    m.metadata.rebuildCount = 0
                }
                return reset
            }

            guard let resetStats = shouldResetStats else {
                return
            }

            if resetStats {
                if !isDraining {
                    mic_output_rt_reset_stats(rtStateBox.raw)
                } else {
                    mic_output_rt_reset_gap_anchor(rtStateBox.raw)
                }
            }

            syncDrainTimerOnControlQueue()

            do {
                try ensureSystemListenersOnControlQueue()
            } catch {
                failAttemptOnControlQueue(
                    token: token,
                    state: .failed(String(describing: error)),
                    descriptor: nil,
                    checkImmediateReturn: false
                )
                return
            }

            launchOrQueueAttemptOnControlQueue(.command(token: token))
        }
    }

    // MARK: - Attempt Lifecycle (attemptID + eventGeneration checked before every commit)

    private static func hasPendingStartActionLocked(token: UInt64, machine m: Machine) -> Bool {
        m.pendingItems.contains { item in
            if case .action(.start(let startToken, _)) = item, startToken == token {
                return true
            }
            return false
        }
    }

    private func launchOrQueueAttemptOnControlQueue(_ request: PendingAttempt) {
        enum LaunchDecision {
            case ignore
            case queuedBehindBlockedWorker(token: UInt64, serviceGeneration: UInt64)
            case launch(
                attemptID: UInt64,
                onBegin: (@Sendable (UInt64) -> Void)?,
                onEnd: (@Sendable (UInt64) -> Void)?
            )
        }

        let decision: LaunchDecision = machineLock.withLock { m in
            guard !m.isTornDown, m.wanted, m.latestCommandToken == request.token else {
                return .ignore
            }
            guard case .starting(let phaseToken) = m.phase, phaseToken == request.token else {
                return .ignore
            }
            if m.runningWorkerAttemptID != nil {
                m.pendingAttempt = request
                return .queuedBehindBlockedWorker(
                    token: request.token,
                    serviceGeneration: m.serviceGeneration
                )
            }

            let attemptID = m.nextAttemptID
            m.nextAttemptID &+= 1
            if m.nextAttemptID == 0 {
                m.nextAttemptID = 1
            }

            m.pendingAttempt = nil
            m.runningWorkerAttemptID = attemptID
            m.activeAttempt = Attempt(
                id: attemptID,
                token: request.token,
                isRebuild: request.isRebuild,
                eventGeneration: m.eventGeneration,
                serviceGeneration: m.serviceGeneration,
                stage: .queued
            )
            return .launch(
                attemptID: attemptID,
                onBegin: m.testingOnWorkerBegin,
                onEnd: m.testingOnWorkerEnd
            )
        }

        switch decision {
        case .ignore:
            return
        case .queuedBehindBlockedWorker(let token, let serviceGeneration):
            adoptWatchedDeviceForQueuedAttemptOnControlQueue(
                token: token,
                serviceGeneration: serviceGeneration
            )
        case .launch(let attemptID, let onBegin, let onEnd):
            onBegin?(attemptID)
            dispatchAttemptOnOpenQueue(attemptID: attemptID, onWorkerEnd: onEnd)
        }
    }

    /// When a start or rebuild request queues behind a blocked worker,
    /// ensure the chosen device is watched immediately (independently of the blocked worker)
    /// and its liveness is checked at once so alive-only losses never strand output in `.starting`.
    private func adoptWatchedDeviceForQueuedAttemptOnControlQueue(
        token: UInt64,
        serviceGeneration: UInt64
    ) {
        let current = backend.findDevice(exactUID: Self.requiredDeviceUID)

        let stillQueued: Bool = machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  m.latestCommandToken == token,
                  m.serviceGeneration == serviceGeneration,
                  m.runningWorkerAttemptID != nil,
                  m.activeAttempt == nil,
                  m.pendingAttempt?.token == token,
                  case .starting(let phaseToken) = m.phase,
                  phaseToken == token else {
                return false
            }
            return true
        }
        guard stillQueued else { return }

        guard let chosen = current, Self.isValidCapabilities(chosen) else {
            let cancelled: Bool = machineLock.withLock { m in
                guard !m.isTornDown,
                      m.wanted,
                      m.latestCommandToken == token,
                      m.serviceGeneration == serviceGeneration,
                      m.runningWorkerAttemptID != nil,
                      m.activeAttempt == nil,
                      case .starting(let phaseToken) = m.phase,
                      phaseToken == token else {
                    return false
                }
                m.pendingAttempt = nil
                return true
            }
            if cancelled {
                failAttemptOnControlQueue(
                    token: token,
                    state: .deviceMissing,
                    descriptor: current,
                    checkImmediateReturn: false
                )
            }
            return
        }

        let outcome: DeviceWatch.WatchOutcome
        do {
            outcome = try deviceWatch.watch(
                deviceID: chosen.deviceID,
                serviceGeneration: serviceGeneration,
                handler: { [weak self] event in
                    self?.enqueueBackendEvent(event)
                },
                shouldAdopt: { [weak self] in
                    guard let self else { return false }
                    return self.machineLock.withLock { m in
                        guard !m.isTornDown,
                              m.wanted,
                              m.serviceGeneration == serviceGeneration,
                              m.latestCommandToken == token,
                              case .starting(let phaseToken) = m.phase,
                              phaseToken == token else {
                            return false
                        }
                        return true
                    }
                }
            )
        } catch {
            let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
            let cancelled: Bool = machineLock.withLock { m in
                guard !m.isTornDown,
                      m.wanted,
                      m.latestCommandToken == token,
                      m.serviceGeneration == serviceGeneration,
                      m.activeAttempt == nil,
                      case .starting(let phaseToken) = m.phase,
                      phaseToken == token else {
                    return false
                }
                m.pendingAttempt = nil
                return true
            }
            guard cancelled else { return }
            if refreshed == nil || refreshed?.isAlive == false || refreshed?.deviceID != chosen.deviceID {
                let hasLiveReplacement = refreshed.map { Self.isValidCapabilities($0) } ?? false
                failAttemptOnControlQueue(
                    token: token,
                    state: .deviceMissing,
                    descriptor: refreshed,
                    checkImmediateReturn: hasLiveReplacement
                )
            } else {
                failAttemptOnControlQueue(
                    token: token,
                    state: .failed(String(describing: error)),
                    descriptor: refreshed,
                    checkImmediateReturn: false
                )
            }
            return
        }

        switch outcome {
        case .superseded:
            return
        case .watching(let alive):
            guard !alive else { return }
            deviceWatch.clearIfWatching(chosen.deviceID)
            let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
            let cancelled: Bool = machineLock.withLock { m in
                guard !m.isTornDown,
                      m.wanted,
                      m.latestCommandToken == token,
                      m.serviceGeneration == serviceGeneration,
                      m.activeAttempt == nil,
                      case .starting(let phaseToken) = m.phase,
                      phaseToken == token else {
                    return false
                }
                m.pendingAttempt = nil
                return true
            }
            guard cancelled else { return }
            let hasLiveReplacement = refreshed.map {
                $0.deviceID != chosen.deviceID && Self.isValidCapabilities($0)
            } ?? false
            failAttemptOnControlQueue(
                token: token,
                state: .deviceMissing,
                descriptor: refreshed,
                checkImmediateReturn: hasLiveReplacement
            )
        }
    }

    /// As soon as a live replacement device is about to be reported as returned,
    /// move `DeviceWatch` onto it and read its liveness once after installing before firing
    /// `onDeviceReturned`. Never publishes `onDeviceReturned` for an already-dead device.
    private func watchReturnedDeviceOnControlQueue(
        descriptor initialCandidate: AudioDeviceDescriptor,
        expectedToken: UInt64,
        serviceGeneration: UInt64
    ) {
        var candidate: AudioDeviceDescriptor? = initialCandidate
        var attempts = 0

        while let current = candidate, attempts < 4 {
            attempts += 1
            guard Self.isValidCapabilities(current) else {
                machineLock.withLock { m in
                    guard !m.isTornDown, m.wanted, m.latestCommandToken == expectedToken else { return }
                    m.lastKnownDeviceDescriptor = current
                }
                return
            }

            let canWatch: Bool = machineLock.withLock { m in
                guard !m.isTornDown,
                      m.wanted,
                      m.latestCommandToken == expectedToken,
                      m.serviceGeneration == serviceGeneration else {
                    return false
                }
                switch m.phase {
                case .deviceMissing(let t), .failed(let t, _):
                    return t == expectedToken
                case .stopped, .starting, .running:
                    return false
                }
            }
            guard canWatch else { return }

            let outcome: DeviceWatch.WatchOutcome
            do {
                outcome = try deviceWatch.watch(
                    deviceID: current.deviceID,
                    serviceGeneration: serviceGeneration,
                    handler: { [weak self] event in
                        self?.enqueueBackendEvent(event)
                    },
                    shouldAdopt: { [weak self] in
                        guard let self else { return false }
                        return self.machineLock.withLock { m in
                            guard !m.isTornDown,
                                  m.wanted,
                                  m.serviceGeneration == serviceGeneration,
                                  m.latestCommandToken == expectedToken else {
                                return false
                            }
                            switch m.phase {
                            case .deviceMissing(let t), .failed(let t, _), .starting(let t):
                                return t == expectedToken
                            case .stopped, .running:
                                return false
                            }
                        }
                    }
                )
            } catch {
                deviceWatch.clear()
                let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
                if let refreshed,
                   refreshed.deviceID != current.deviceID,
                   Self.isValidCapabilities(refreshed) {
                    candidate = refreshed
                    continue
                }
                if refreshed == nil || refreshed?.isAlive == false {
                    machineLock.withLock { m in
                        guard !m.isTornDown, m.wanted, m.latestCommandToken == expectedToken else { return }
                        m.lastKnownDeviceDescriptor = refreshed
                    }
                } else {
                    failAttemptOnControlQueue(
                        token: expectedToken,
                        state: .failed(String(describing: error)),
                        descriptor: refreshed,
                        checkImmediateReturn: false
                    )
                }
                return
            }

            switch outcome {
            case .superseded:
                return
            case .watching(let alive):
                if alive {
                    machineLock.withLock { m in
                        guard !m.isTornDown,
                              m.wanted,
                              m.latestCommandToken == expectedToken,
                              m.serviceGeneration == serviceGeneration else {
                            return
                        }
                        switch m.phase {
                        case .deviceMissing(let t), .failed(let t, _):
                            guard t == expectedToken else { return }
                            m.lastKnownDeviceDescriptor = current
                            enqueueDeviceReturnedLocked(machine: &m)
                        case .stopped, .starting, .running:
                            break
                        }
                    }
                    return
                } else {
                    // Device died right before or during listener installation.
                    deviceWatch.clearIfWatching(current.deviceID)
                    let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
                    if let refreshed,
                       refreshed.deviceID != current.deviceID,
                       Self.isValidCapabilities(refreshed) {
                        candidate = refreshed
                        continue
                    }
                    machineLock.withLock { m in
                        guard !m.isTornDown, m.wanted, m.latestCommandToken == expectedToken else { return }
                        m.lastKnownDeviceDescriptor = refreshed
                    }
                    return
                }
            }
        }
    }

    private func checkAttemptActiveForOpenQueue(_ attemptID: UInt64) -> Bool {
        machineLock.withLock { m in
            guard !m.isTornDown, let attempt = m.activeAttempt, attempt.id == attemptID else {
                return false
            }
            return m.eventGeneration == attempt.eventGeneration
                && m.wanted
                && m.latestCommandToken == attempt.token
        }
    }

    private func dispatchAttemptOnOpenQueue(
        attemptID: UInt64,
        onWorkerEnd: (@Sendable (UInt64) -> Void)?
    ) {
        let backend = self.backend
        let deviceWatch = self.deviceWatch
        let rtStateBox = self.rtStateBox
        let openQueue = self.openQueue
        let requiredUID = Self.requiredDeviceUID
        let clientFormat = Self.clientFormat

        openQueue.async { [weak self] in
            openQueue.setSpecific(key: Self.workerAttemptKey.key, value: attemptID)
            defer { openQueue.setSpecific(key: Self.workerAttemptKey.key, value: nil) }
            // Helper to check attempt liveness + event generation WITHOUT retaining self across blocking calls.
            let checkStillValid: @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.checkAttemptActiveForOpenQueue(attemptID)
            }

            let disposeOrphanCompletion: @Sendable (WorkerCompletion) -> Void = { completion in
                if case .readyToCommit(let unit, _) = completion {
                    mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                    unit.stopAndDispose()
                    mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                }
            }

            let finishWorker: (WorkerCompletion) -> Void = { [weak self] completion in
                guard let self else {
                    disposeOrphanCompletion(completion)
                    onWorkerEnd?(attemptID)
                    return
                }
                self.controlQueue.async { [weak self] in
                    guard let self else {
                        // Retain `rtStateBox` (via `disposeOrphanCompletion`) until the started unit
                        // is stopped and render-quiesced so C RT state can never be freed while
                        // an IO render callback is still active.
                        disposeOrphanCompletion(completion)
                        onWorkerEnd?(attemptID)
                        return
                    }
                    self.runOnControlQueueOwned {
                        self.handleWorkerFinishedOnControlQueue(
                            attemptID: attemptID,
                            completion: completion,
                            onWorkerEnd: onWorkerEnd
                        )
                    }
                }
            }

            // Step 0: Check attempt and event generation before touching HAL discovery.
            guard checkStillValid() else {
                finishWorker(.eventInterrupted)
                return
            }

            do {
                guard let strongSelf = self else {
                    finishWorker(.cancelled)
                    return
                }
                let ok = strongSelf.machineLock.withLock { m -> Bool in
                    guard !m.isTornDown, var attempt = m.activeAttempt, attempt.id == attemptID else {
                        return false
                    }
                    guard m.eventGeneration == attempt.eventGeneration
                        && m.wanted
                        && m.latestCommandToken == attempt.token else {
                        return false
                    }
                    attempt.stage = .opening
                    m.activeAttempt = attempt
                    return true
                }
                if !ok {
                    finishWorker(.eventInterrupted)
                    return
                }
            }

            guard let descriptor = backend.findDevice(exactUID: requiredUID) else {
                guard checkStillValid() else {
                    finishWorker(.eventInterrupted)
                    return
                }
                finishWorker(.deviceMissing(descriptor: nil, checkImmediateReturn: false))
                return
            }
            guard descriptor.isAlive else {
                guard checkStillValid() else {
                    finishWorker(.eventInterrupted)
                    return
                }
                finishWorker(.deviceMissing(descriptor: descriptor, checkImmediateReturn: false))
                return
            }

            // Record the candidate descriptor on this attempt and capture its serviceGeneration + token.
            let watchContext: (serviceGeneration: UInt64, token: UInt64)?
            do {
                guard let strongSelf = self else {
                    finishWorker(.cancelled)
                    return
                }
                watchContext = strongSelf.machineLock.withLock { m -> (UInt64, UInt64)? in
                    guard !m.isTornDown, var attempt = m.activeAttempt, attempt.id == attemptID else {
                        return nil
                    }
                    guard m.eventGeneration == attempt.eventGeneration
                        && m.wanted
                        && m.latestCommandToken == attempt.token else {
                        return nil
                    }
                    attempt.descriptor = descriptor
                    m.activeAttempt = attempt
                    return (attempt.serviceGeneration, attempt.token)
                }
            }

            guard let watchContext else {
                finishWorker(.eventInterrupted)
                return
            }

            // Watch the chosen device via `DeviceWatch` BEFORE `openUnit` and read
            // liveness once immediately after installation. `self` is NOT strongly retained across
            // `installDeviceListeners` or `isDeviceAlive`.
            let watchOutcome: DeviceWatch.WatchOutcome
            do {
                watchOutcome = try deviceWatch.watch(
                    deviceID: descriptor.deviceID,
                    serviceGeneration: watchContext.serviceGeneration,
                    handler: { [weak self] event in
                        self?.enqueueBackendEvent(event)
                    },
                    shouldAdopt: { [weak self] in
                        guard let self else { return false }
                        return self.machineLock.withLock { m in
                            guard !m.isTornDown,
                                  m.wanted,
                                  m.serviceGeneration == watchContext.serviceGeneration,
                                  case .starting(let phaseToken) = m.phase,
                                  phaseToken == watchContext.token else {
                                return false
                            }
                            return true
                        }
                    }
                )
            } catch {
                guard checkStillValid() else {
                    finishWorker(.eventInterrupted)
                    return
                }
                let refreshed = backend.findDevice(exactUID: requiredUID)
                if refreshed == nil || refreshed?.isAlive == false || refreshed?.deviceID != descriptor.deviceID {
                    let hasLiveReplacement = refreshed.map { Self.isValidCapabilities($0) } ?? false
                    finishWorker(.deviceMissing(descriptor: refreshed, checkImmediateReturn: hasLiveReplacement))
                } else {
                    finishWorker(.failed(reason: String(describing: error), descriptor: refreshed))
                }
                return
            }

            switch watchOutcome {
            case .superseded:
                finishWorker(.eventInterrupted)
                return
            case .watching(let aliveAfterListenerInstall):
                guard checkStillValid() else {
                    finishWorker(.eventInterrupted)
                    return
                }
                guard aliveAfterListenerInstall else {
                    let refreshed = backend.findDevice(exactUID: requiredUID)
                    let hasLiveReplacement = refreshed.map {
                        $0.deviceID != descriptor.deviceID && Self.isValidCapabilities($0)
                    } ?? false
                    finishWorker(.deviceMissing(descriptor: refreshed, checkImmediateReturn: hasLiveReplacement))
                    return
                }
            }

            // Step 1: Open the AUHAL unit (potentially blocking on TCC; `self` is NOT retained here!).
            // Device listeners are ALREADY installed and watching `descriptor.deviceID`.
            let unit: any OutputUnitHandle
            do {
                let rawUnit = try backend.openUnit(
                    for: descriptor,
                    requiredUID: requiredUID,
                    clientFormat: clientFormat,
                    rtState: rtStateBox.sendableRef
                )
                #if DEBUG
                unit = TrackedOutputUnitHandle(rawUnit)
                #else
                unit = rawUnit
                #endif
            } catch {
                guard checkStillValid() else {
                    finishWorker(.eventInterrupted)
                    return
                }
                let refreshed = backend.findDevice(exactUID: requiredUID)
                if refreshed == nil || refreshed?.isAlive == false || refreshed?.deviceID != descriptor.deviceID {
                    let hasLiveReplacement = refreshed.map { Self.isValidCapabilities($0) } ?? false
                    finishWorker(.deviceMissing(descriptor: refreshed, checkImmediateReturn: hasLiveReplacement))
                } else {
                    finishWorker(.failed(reason: String(describing: error), descriptor: refreshed))
                }
                return
            }

            // Step 2: Defense-in-depth read-back check; never start an unbound or mismatched unit.
            let verifiedBoundID = unit.readBoundDeviceID()
            guard checkStillValid() else {
                unit.stopAndDispose()
                finishWorker(.eventInterrupted)
                return
            }
            guard verifiedBoundID != AudioObjectID(kAudioObjectUnknown),
                  verifiedBoundID == descriptor.deviceID,
                  unit.deviceUID == requiredUID else {
                unit.stopAndDispose()
                let err = OutputBackendError.startRefusedUnbound(
                    expected: descriptor.deviceID,
                    actual: verifiedBoundID
                )
                finishWorker(.failed(reason: err.description, descriptor: descriptor))
                return
            }

            // Step 3: Pass the attempt-ID + event-generation validity
            // predicate into `unit.start(beforeHardwareStart:)` so it runs AFTER the backend's
            // synchronous binding and UID queries, immediately before AudioOutputUnitStart.
            // Device rendering remains GATED OFF (`renderEnabled == false`) and drain keeps running
            // while `unit.start()` executes (or blocks). `self` is NOT retained across `unit.start()`.
            let beforeHardwareStart: @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.machineLock.withLock { m in
                    guard !m.isTornDown,
                          var attempt = m.activeAttempt,
                          attempt.id == attemptID,
                          m.eventGeneration == attempt.eventGeneration,
                          m.wanted,
                          m.latestCommandToken == attempt.token else {
                        return false
                    }
                    attempt.stage = .starting
                    m.activeAttempt = attempt
                    return true
                }
            }

            mic_output_rt_set_render_enabled(rtStateBox.raw, false)
            do {
                try unit.start(beforeHardwareStart: beforeHardwareStart)
            } catch OutputBackendError.startCancelled {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                finishWorker(.eventInterrupted)
                return
            } catch {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                guard checkStillValid() else {
                    finishWorker(.eventInterrupted)
                    return
                }
                let refreshed = backend.findDevice(exactUID: requiredUID)
                if refreshed == nil || refreshed?.isAlive == false || refreshed?.deviceID != descriptor.deviceID {
                    let hasLiveReplacement = refreshed.map { Self.isValidCapabilities($0) } ?? false
                    finishWorker(.deviceMissing(descriptor: refreshed, checkImmediateReturn: hasLiveReplacement))
                } else {
                    finishWorker(.failed(reason: String(describing: error), descriptor: refreshed))
                }
                return
            }

            // Step 4: Post-start revalidation of attempt status, event generation, exact UID,
            // exact deviceID, liveness, capabilities, and rate/buffer consistency BEFORE commit.
            guard checkStillValid() else {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                finishWorker(.eventInterrupted)
                return
            }

            let postStartBoundID = unit.readBoundDeviceID()
            let liveDescriptor = backend.findDevice(exactUID: requiredUID)

            guard checkStillValid() else {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                finishWorker(.eventInterrupted)
                return
            }

            let boundMatches = postStartBoundID != AudioObjectID(kAudioObjectUnknown)
                && postStartBoundID == descriptor.deviceID
                && unit.deviceUID == requiredUID

            guard boundMatches,
                  let live = liveDescriptor,
                  live.uid == requiredUID,
                  live.deviceID == descriptor.deviceID,
                  Self.isValidCapabilities(live) else {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                let hasLiveReplacement = liveDescriptor.map { Self.isValidCapabilities($0) } ?? false
                finishWorker(.deviceMissing(descriptor: liveDescriptor, checkImmediateReturn: hasLiveReplacement))
                return
            }

            if live.sampleRate != descriptor.sampleRate || live.bufferFrameSize != descriptor.bufferFrameSize {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                finishWorker(.needsRebuild)
                return
            }

            finishWorker(.readyToCommit(unit: unit, descriptor: descriptor))
        }
    }

    private func handleWorkerFinishedOnControlQueue(
        attemptID: UInt64,
        completion: WorkerCompletion,
        onWorkerEnd: (@Sendable (UInt64) -> Void)?
    ) {
        // First drain any accepted commands or HAL events that arrived before this completion.
        drainPendingItemsOnControlQueue()

        enum FinishDecision {
            case alreadyInvalidated
            case generationOrTokenMismatch(attempt: Attempt)
            case proceed(attempt: Attempt)
        }

        let decision: FinishDecision = machineLock.withLock { m in
            guard !m.isTornDown, let attempt = m.activeAttempt, attempt.id == attemptID else {
                if m.runningWorkerAttemptID == attemptID {
                    m.runningWorkerAttemptID = nil
                }
                return .alreadyInvalidated
            }

            if m.eventGeneration != attempt.eventGeneration
                || !m.wanted
                || m.latestCommandToken != attempt.token {
                if m.runningWorkerAttemptID == attemptID {
                    m.runningWorkerAttemptID = nil
                }
                m.activeAttempt = nil
                return .generationOrTokenMismatch(attempt: attempt)
            }

            return .proceed(attempt: attempt)
        }

        let disposeCompletionUnit: () -> Void = {
            if case .readyToCommit(let unit, _) = completion {
                mic_output_rt_set_render_enabled(self.rtStateBox.raw, false)
                unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(self.rtStateBox.raw)
            }
        }

        switch decision {
        case .alreadyInvalidated:
            disposeCompletionUnit()
            onWorkerEnd?(attemptID)
            syncDrainTimerOnControlQueue()
            drainPendingItemsOnControlQueue()
            drainPendingAttemptOnControlQueue()

        case .generationOrTokenMismatch(let attempt):
            disposeCompletionUnit()
            onWorkerEnd?(attemptID)
            syncDrainTimerOnControlQueue()
            drainPendingItemsOnControlQueue()

            let restartRequest: PendingAttempt? = machineLock.withLock { m in
                guard !m.isTornDown,
                      m.wanted,
                      let currentToken = m.latestCommandToken,
                      currentToken == attempt.token,
                      case .starting(let phaseToken) = m.phase,
                      phaseToken == currentToken,
                      m.activeAttempt == nil,
                      m.runningWorkerAttemptID == nil,
                      m.pendingAttempt == nil else {
                    return nil
                }
                return attempt.isRebuild ? .rebuild(token: currentToken) : .command(token: currentToken)
            }
            if let restartRequest {
                launchOrQueueAttemptOnControlQueue(restartRequest)
            } else {
                drainPendingAttemptOnControlQueue()
            }

        case .proceed(let attempt):
            switch completion {
            case .cancelled:
                releaseActiveWorkerOnControlQueue(attemptID: attemptID)
                onWorkerEnd?(attemptID)
                syncDrainTimerOnControlQueue()
                drainPendingItemsOnControlQueue()
                drainPendingAttemptOnControlQueue()

            case .eventInterrupted, .needsRebuild:
                releaseActiveWorkerOnControlQueue(attemptID: attemptID)
                onWorkerEnd?(attemptID)
                syncDrainTimerOnControlQueue()
                drainPendingItemsOnControlQueue()
                let pending: PendingAttempt = attempt.isRebuild ? .rebuild(token: attempt.token) : .command(token: attempt.token)
                launchOrQueueAttemptOnControlQueue(pending)

            case .deviceMissing(let desc, let checkReturn):
                releaseActiveWorkerOnControlQueue(attemptID: attemptID)
                onWorkerEnd?(attemptID)
                failAttemptOnControlQueue(
                    token: attempt.token,
                    state: .deviceMissing,
                    descriptor: desc,
                    checkImmediateReturn: checkReturn
                )
                drainPendingAttemptOnControlQueue()

            case .failed(let reason, let desc):
                releaseActiveWorkerOnControlQueue(attemptID: attemptID)
                onWorkerEnd?(attemptID)
                failAttemptOnControlQueue(
                    token: attempt.token,
                    state: .failed(reason),
                    descriptor: desc,
                    checkImmediateReturn: false
                )
                drainPendingAttemptOnControlQueue()

            case .readyToCommit(let unit, let descriptor):
                commitStartedUnitOnControlQueue(
                    attemptID: attemptID,
                    token: attempt.token,
                    isRebuild: attempt.isRebuild,
                    expectedEventGeneration: attempt.eventGeneration,
                    unit: unit,
                    descriptor: descriptor,
                    onWorkerEnd: onWorkerEnd
                )
            }
        }
    }

    private func commitStartedUnitOnControlQueue(
        attemptID: UInt64,
        token: UInt64,
        isRebuild: Bool,
        expectedEventGeneration: UInt64,
        unit: any OutputUnitHandle,
        descriptor: AudioDeviceDescriptor,
        onWorkerEnd: (@Sendable (UInt64) -> Void)?
    ) {
        // Enter committing stage: render is STILL gated off.
        let canProceedToDrainStop: Bool = machineLock.withLock { m in
            guard !m.isTornDown,
                  var attempt = m.activeAttempt,
                  attempt.id == attemptID,
                  m.eventGeneration == expectedEventGeneration,
                  m.pendingItems.isEmpty,
                  m.wanted,
                  m.latestCommandToken == token else {
                return false
            }
            attempt.stage = .committing
            m.activeAttempt = attempt
            return true
        }
        guard canProceedToDrainStop else {
            abortCommitOnControlQueue(
                attemptID: attemptID,
                token: token,
                isRebuild: isRebuild,
                expectedEventGeneration: expectedEventGeneration,
                unit: unit,
                descriptor: descriptor,
                willStartWasEmitted: false,
                onWorkerEnd: onWorkerEnd
            )
            return
        }

        // Step 6a: Quiesce the drain timer AFTER unit.start() succeeded,
        // BEFORE emitting `.willStart(onDevice: true)` and enabling device rendering.
        suppressDrainForCommit = true
        stopDrainTimerIfActiveOnControlQueue(emitWillStop: true)

        // Recheck after drain `.willStop` in case the callback cancelled or an external event arrived.
        let canEmitWillStart: Bool = machineLock.withLock { m in
            guard !m.isTornDown,
                  var attempt = m.activeAttempt,
                  attempt.id == attemptID,
                  m.eventGeneration == expectedEventGeneration,
                  m.pendingItems.isEmpty,
                  m.wanted,
                  m.latestCommandToken == token else {
                return false
            }
            m.metadata.sampleRate = unit.deviceSampleRate
            m.metadata.bufferFrames = unit.deviceBufferFrames
            m.metadata.boundDeviceID = descriptor.deviceID
            m.metadata.boundDeviceUID = descriptor.uid
            m.timing = unit.timing
            attempt.willStartEmitted = true
            m.activeAttempt = attempt
            return true
        }

        guard canEmitWillStart else {
            suppressDrainForCommit = false
            abortCommitOnControlQueue(
                attemptID: attemptID,
                token: token,
                isRebuild: isRebuild,
                expectedEventGeneration: expectedEventGeneration,
                unit: unit,
                descriptor: descriptor,
                willStartWasEmitted: false,
                onWorkerEnd: onWorkerEnd
            )
            return
        }

        // Step 6b: Synchronously complete `.willStart(unit.timing, onDevice: true)`
        // BEFORE enabling device rendering callbacks.
        emitStreamEvent(.willStart(unit.timing, onDevice: true))
        suppressDrainForCommit = false

        // Step 6c: Compare attempt ID AND event generation in the SAME
        // critical section that enables rendering and publishes `.running`.
        let committed: Bool = machineLock.withLock { m in
            guard !m.isTornDown,
                  let attempt = m.activeAttempt,
                  attempt.id == attemptID,
                  m.eventGeneration == expectedEventGeneration,
                  m.pendingItems.isEmpty,
                  m.wanted,
                  m.latestCommandToken == token else {
                return false
            }

            if isRebuild || m.hasStartedOnDeviceSinceStop {
                m.metadata.rebuildCount &+= 1
            }
            m.hasStartedOnDeviceSinceStop = true
            m.lastKnownDeviceDescriptor = descriptor
            m.activeAttempt = nil
            m.runningWorkerAttemptID = nil
            // `deviceWatch` remains continuously installed for `descriptor.deviceID`.
            m.phase = .running(
                ActiveDevice(
                    attemptID: attemptID,
                    token: token,
                    eventGeneration: expectedEventGeneration,
                    unit: unit,
                    descriptor: descriptor
                )
            )
            mic_output_rt_set_render_enabled(rtStateBox.raw, true)
            publishStateLocked(token: token, state: .running, machine: &m)
            return true
        }

        if committed {
            onWorkerEnd?(attemptID)
            drainPendingItemsOnControlQueue()
            return
        }

        abortCommitOnControlQueue(
            attemptID: attemptID,
            token: token,
            isRebuild: isRebuild,
            expectedEventGeneration: expectedEventGeneration,
            unit: unit,
            descriptor: descriptor,
            willStartWasEmitted: true,
            onWorkerEnd: onWorkerEnd
        )
    }

    private func abortCommitOnControlQueue(
        attemptID: UInt64,
        token: UInt64,
        isRebuild: Bool,
        expectedEventGeneration: UInt64,
        unit: any OutputUnitHandle,
        descriptor: AudioDeviceDescriptor,
        willStartWasEmitted: Bool,
        onWorkerEnd: (@Sendable (UInt64) -> Void)?
    ) {
        mic_output_rt_set_render_enabled(rtStateBox.raw, false)

        let tornDown: Bool = machineLock.withLock { m in
            if m.activeAttempt?.id == attemptID {
                m.activeAttempt = nil
            }
            switch m.phase {
            case .running:
                // Do not clear metadata if a newer unit somehow became running.
                break
            case .starting, .stopped, .deviceMissing, .failed:
                m.metadata.clearDevice()
                m.timing = Self.drainTiming
            }
            return m.isTornDown
        }

        unit.stopAndDispose()
        mic_output_rt_wait_render_quiescent(rtStateBox.raw)

        if willStartWasEmitted && !tornDown {
            emitStreamEvent(.willStop)
        }

        machineLock.withLock { m in
            if m.runningWorkerAttemptID == attemptID {
                m.runningWorkerAttemptID = nil
            }
        }
        onWorkerEnd?(attemptID)

        guard !tornDown else { return }

        syncDrainTimerOnControlQueue()

        // Process any outstanding commands and external events (e.g., device removal, service restart,
        // or rate change that arrived during `.willStart`).
        drainPendingItemsOnControlQueue()

        // If we are still `.starting` for this token after draining all events (e.g., a rate change
        // or benign event arrived during `.willStart`), start over with a fresh attempt.
        let restartRequest: PendingAttempt? = machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  let currentToken = m.latestCommandToken,
                  currentToken == token,
                  case .starting(let phaseToken) = m.phase,
                  phaseToken == currentToken,
                  m.activeAttempt == nil,
                  m.runningWorkerAttemptID == nil,
                  m.pendingAttempt == nil else {
                return nil
            }
            return isRebuild ? .rebuild(token: currentToken) : .command(token: currentToken)
        }

        if let restartRequest {
            launchOrQueueAttemptOnControlQueue(restartRequest)
        } else {
            drainPendingAttemptOnControlQueue()
        }
    }

    private func releaseActiveWorkerOnControlQueue(attemptID: UInt64) {
        machineLock.withLock { m in
            if m.runningWorkerAttemptID == attemptID {
                m.runningWorkerAttemptID = nil
            }
            if m.activeAttempt?.id == attemptID {
                m.activeAttempt = nil
            }
        }
    }

    private func drainPendingAttemptOnControlQueue() {
        let next: PendingAttempt? = machineLock.withLock { m in
            guard !m.isTornDown, m.runningWorkerAttemptID == nil, let pending = m.pendingAttempt else {
                return nil
            }
            m.pendingAttempt = nil
            guard m.wanted, m.latestCommandToken == pending.token else {
                return nil
            }
            return pending
        }

        guard let request = next else { return }

        do {
            try ensureSystemListenersOnControlQueue()
        } catch {
            failAttemptOnControlQueue(
                token: request.token,
                state: .failed(String(describing: error)),
                descriptor: nil,
                checkImmediateReturn: false
            )
            return
        }

        syncDrainTimerOnControlQueue()
        launchOrQueueAttemptOnControlQueue(request)
    }

    private func failAttemptOnControlQueue(
        token: UInt64,
        state: OutputState,
        descriptor: AudioDeviceDescriptor?,
        checkImmediateReturn: Bool
    ) {
        syncDrainTimerOnControlQueue()

        let stillMatchesToken: Bool = machineLock.withLock { m in
            !m.isTornDown && m.wanted && m.latestCommandToken == token
        }
        guard stillMatchesToken else { return }

        if !checkImmediateReturn {
            // No live replacement to move onto: clear any dead/failed device watch BEFORE
            // publishing state so listener count is already zero when `.deviceMissing`/`.failed` fires.
            deviceWatch.clear()
        }

        let publishInfo: (serviceGeneration: UInt64, immediateCandidate: AudioDeviceDescriptor?)? =
            machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, m.latestCommandToken == token else {
                    return nil
                }
                m.metadata.clearDevice()
                m.timing = Self.drainTiming
                if !checkImmediateReturn {
                    m.lastKnownDeviceDescriptor = descriptor
                } else {
                    // Do not record the replacement as already-seen until `watchReturnedDeviceOnControlQueue`
                    // confirms it is alive and emits `onDeviceReturned`.
                    m.lastKnownDeviceDescriptor = nil
                }

                switch state {
                case .deviceMissing:
                    m.phase = .deviceMissing(token: token)
                case .failed(let reason):
                    m.phase = .failed(token: token, reason: reason)
                default:
                    break
                }
                publishStateLocked(token: token, state: state, machine: &m)

                guard checkImmediateReturn else {
                    return (m.serviceGeneration, nil)
                }
                if let descriptor, Self.isValidCapabilities(descriptor) {
                    return (m.serviceGeneration, descriptor)
                }
                return (m.serviceGeneration, nil)
            }

        guard checkImmediateReturn, let info = publishInfo else { return }

        let candidate: AudioDeviceDescriptor?
        if let immediate = info.immediateCandidate {
            candidate = immediate
        } else if let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID),
                  Self.isValidCapabilities(refreshed) {
            candidate = refreshed
        } else {
            candidate = nil
        }

        if let candidate {
            watchReturnedDeviceOnControlQueue(
                descriptor: candidate,
                expectedToken: token,
                serviceGeneration: info.serviceGeneration
            )
        } else {
            deviceWatch.clear()
        }
    }

    private enum RebuildCommitOutcome {
        case completed
        case eventGenerationChanged
    }

    /// Validates `active.attemptID` AND `eventGeneration` in the same
    /// critical section that detaches the running unit, obtains the CURRENT `latestCommandToken`
    /// atomically (never dropping a rebuild because a newer running token arrived), and starts over
    /// if `eventGeneration` changed.
    private func beginRebuildOnControlQueue(
        expectedAttemptID: UInt64,
        expectedEventGeneration: UInt64,
        targetDescriptor: AudioDeviceDescriptor
    ) -> RebuildCommitOutcome {
        let beforeHook = machineLock.withLock { $0.testingBeforeBeginRebuildHook }
        beforeHook?()

        enum DetachDecision {
            case detached(active: ActiveDevice, token: UInt64, serviceGeneration: UInt64)
            case generationChanged
            case ignore
        }

        let decision: DetachDecision = machineLock.withLock { m in
            guard !m.isTornDown, m.wanted, let currentToken = m.latestCommandToken else {
                return .ignore
            }
            guard case .running(let active) = m.phase,
                  active.attemptID == expectedAttemptID else {
                return .ignore
            }
            guard m.eventGeneration == expectedEventGeneration,
                  m.pendingItems.isEmpty else {
                return .generationChanged
            }
            mic_output_rt_set_render_enabled(rtStateBox.raw, false)
            m.phase = .starting(token: currentToken)
            m.pendingRunningConfirmationToken = nil
            m.metadata.clearDevice()
            m.timing = Self.drainTiming
            publishStateLocked(token: currentToken, state: .starting, machine: &m)
            return .detached(
                active: active,
                token: currentToken,
                serviceGeneration: m.serviceGeneration
            )
        }

        switch decision {
        case .ignore:
            return .completed

        case .generationChanged:
            return .eventGenerationChanged

        case .detached(let active, let detachToken, let serviceGen):
            active.unit.stopAndDispose()
            mic_output_rt_wait_render_quiescent(rtStateBox.raw)

            if targetDescriptor.deviceID != active.descriptor.deviceID {
                // Replacement device chosen for rebuild: move DeviceWatch off the old device
                // onto the replacement right away and check liveness once after installing.
                do {
                    let watchOutcome = try deviceWatch.watch(
                        deviceID: targetDescriptor.deviceID,
                        serviceGeneration: serviceGen,
                        handler: { [weak self] event in
                            self?.enqueueBackendEvent(event)
                        },
                        shouldAdopt: { [weak self] in
                            guard let self else { return false }
                            return self.machineLock.withLock { m in
                                guard !m.isTornDown,
                                      m.wanted,
                                      m.serviceGeneration == serviceGen,
                                      m.latestCommandToken == detachToken,
                                      case .starting(let t) = m.phase,
                                      t == detachToken else {
                                    return false
                                }
                                return true
                            }
                        }
                    )
                    if case .watching(let alive) = watchOutcome, !alive {
                        deviceWatch.clearIfWatching(targetDescriptor.deviceID)
                        emitStreamEvent(.willStop)
                        syncDrainTimerOnControlQueue()
                        let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
                        let hasReplacement = refreshed.map {
                            $0.deviceID != targetDescriptor.deviceID && Self.isValidCapabilities($0)
                        } ?? false
                        failAttemptOnControlQueue(
                            token: detachToken,
                            state: .deviceMissing,
                            descriptor: refreshed,
                            checkImmediateReturn: hasReplacement
                        )
                        return .completed
                    }
                } catch {
                    deviceWatch.clearIfWatching(active.descriptor.deviceID)
                    emitStreamEvent(.willStop)
                    syncDrainTimerOnControlQueue()
                    let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
                    if refreshed == nil || refreshed?.isAlive == false || refreshed?.deviceID != targetDescriptor.deviceID {
                        let hasReplacement = refreshed.map { Self.isValidCapabilities($0) } ?? false
                        failAttemptOnControlQueue(
                            token: detachToken,
                            state: .deviceMissing,
                            descriptor: refreshed,
                            checkImmediateReturn: hasReplacement
                        )
                    } else {
                        failAttemptOnControlQueue(
                            token: detachToken,
                            state: .failed(String(describing: error)),
                            descriptor: refreshed,
                            checkImmediateReturn: false
                        )
                    }
                    return .completed
                }
            }
            // For same-device rebuilds, `deviceWatch` remains continuously installed across
            // teardown, `.willStop`, and the replacement attempt.
            emitStreamEvent(.willStop)

            syncDrainTimerOnControlQueue()

            // Drain any command or event that arrived during teardown before launching rebuild.
            drainPendingItemsOnControlQueue()

            let rebuildToken: UInt64? = machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, let currentToken = m.latestCommandToken else {
                    return nil
                }
                if case .starting(let phaseToken) = m.phase,
                   phaseToken == currentToken,
                   m.activeAttempt == nil,
                   m.pendingAttempt == nil {
                    return currentToken
                }
                return nil
            }
            if let rebuildToken {
                launchOrQueueAttemptOnControlQueue(.rebuild(token: rebuildToken))
            }
            return .completed
        }
    }

    // MARK: - HAL Listeners & Events (controlQueue)

    private func ensureSystemListenersOnControlQueue() throws {
        guard !systemListenersInstalled else { return }
        try backend.installSystemListeners { [weak self] event in
            self?.enqueueBackendEvent(event)
        }
        systemListenersInstalled = true
    }

    private func removeSystemListenersOnControlQueue() {
        guard systemListenersInstalled else { return }
        backend.removeSystemListeners()
        systemListenersInstalled = false
    }

    private func reinstallSystemListenersOnControlQueue() throws {
        backend.removeSystemListeners()
        systemListenersInstalled = false
        try backend.installSystemListeners { [weak self] event in
            self?.enqueueBackendEvent(event)
        }
        systemListenersInstalled = true
    }

    private func enqueueBackendEvent(_ event: BackendEvent) {
        let shouldDispatch: Bool = machineLock.withLock { m in
            guard !m.isTornDown else { return false }
            m.eventGeneration &+= 1
            let generation = m.eventGeneration
            m.pendingItems.append(.backendEvent(QueuedBackendEvent(event: event, generation: generation)))
            return claimControlDrainLocked(&m)
        }
        if shouldDispatch {
            dispatchControlDrain()
        }
    }

    private func handleBackendEventOnControlQueue(_ queued: QueuedBackendEvent) {
        switch queued.event {
        case .audioServiceRestarted:
            handleAudioServiceRestartedOnControlQueue()

        case .deviceIsAliveChanged(let changedID):
            handleDeviceIsAliveChangedOnControlQueue(changedID: changedID)

        case .deviceListChanged:
            handleDeviceListChangedOnControlQueue()

        case .sampleRateChanged(let changedID), .bufferFrameSizeChanged(let changedID):
            handleDeviceParameterChangedOnControlQueue(changedID: changedID)
        }
    }

    private func handleAudioServiceRestartedOnControlQueue() {
        enum RestartContext {
            case wasRunning(active: ActiveDevice, token: UInt64, serviceGeneration: UInt64)
            case wasStarting(token: UInt64, serviceGeneration: UInt64)
            case pendingStartOnly(token: UInt64, serviceGeneration: UInt64)
            case wasUnavailable(token: UInt64, serviceGeneration: UInt64)
            case none
        }

        let context: RestartContext = machineLock.withLock { m in
            guard !m.isTornDown, m.wanted, let token = m.latestCommandToken else {
                return .none
            }
            m.serviceGeneration &+= 1
            let newServiceGeneration = m.serviceGeneration
            deviceWatch.advanceServiceGeneration(newServiceGeneration)
            m.pendingRunningConfirmationToken = nil

            switch m.phase {
            case .running(let active):
                m.lastKnownDeviceDescriptor = nil
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                m.phase = .deviceMissing(token: token)
                m.metadata.clearDevice()
                m.timing = Self.drainTiming
                return .wasRunning(
                    active: active,
                    token: token,
                    serviceGeneration: newServiceGeneration
                )

            case .starting(let phaseToken):
                if Self.hasPendingStartActionLocked(token: phaseToken, machine: m) {
                    // This service restart arrived BEFORE `.action(.start(phaseToken))` executed:
                    // clear stale device watch and reinstall system listeners, then let the queued
                    // start action discover the post-restart daemon without a false `.deviceMissing`.
                    m.lastKnownDeviceDescriptor = nil
                    m.activeAttempt = nil
                    m.pendingAttempt = nil
                    return .pendingStartOnly(token: token, serviceGeneration: newServiceGeneration)
                }
                // Invalidate any blocked worker immediately (preserving
                // `runningWorkerAttemptID` for serialization) and publish `.deviceMissing` at once.
                m.lastKnownDeviceDescriptor = nil
                m.activeAttempt = nil
                m.pendingAttempt = nil
                m.phase = .deviceMissing(token: token)
                m.metadata.clearDevice()
                m.timing = Self.drainTiming
                return .wasStarting(token: token, serviceGeneration: newServiceGeneration)

            case .deviceMissing, .failed:
                m.activeAttempt = nil
                m.pendingAttempt = nil
                return .wasUnavailable(token: token, serviceGeneration: newServiceGeneration)

            case .stopped:
                return .none
            }
        }

        let token: UInt64
        let newServiceGeneration: UInt64
        let activeDevice: ActiveDevice?
        enum PostReinstallBehavior {
            case reportMissingNow
            case notifyReturnIfUnavailable
            case none
        }
        let postReinstall: PostReinstallBehavior

        switch context {
        case .none:
            return
        case .wasRunning(let active, let t, let gen):
            activeDevice = active
            token = t
            newServiceGeneration = gen
            postReinstall = .reportMissingNow
        case .wasStarting(let t, let gen):
            activeDevice = nil
            token = t
            newServiceGeneration = gen
            postReinstall = .reportMissingNow
        case .pendingStartOnly(let t, let gen):
            activeDevice = nil
            token = t
            newServiceGeneration = gen
            postReinstall = .none
        case .wasUnavailable(let t, let gen):
            activeDevice = nil
            token = t
            newServiceGeneration = gen
            postReinstall = .notifyReturnIfUnavailable
        }

        // Old HAL device listeners belong to the restarted daemon instance.
        deviceWatch.clear()

        if let active = activeDevice {
            active.unit.stopAndDispose()
            mic_output_rt_wait_render_quiescent(rtStateBox.raw)
            emitStreamEvent(.willStop)
        }

        do {
            try reinstallSystemListenersOnControlQueue()
        } catch {
            // Do not mask listener reinstallation failure after service restart.
            let currentToken = machineLock.withLock { m -> UInt64 in
                m.activeAttempt = nil
                m.pendingAttempt = nil
                return m.latestCommandToken ?? token
            }
            failAttemptOnControlQueue(
                token: currentToken,
                state: .failed(String(describing: error)),
                descriptor: nil,
                checkImmediateReturn: false
            )
            return
        }

        switch postReinstall {
        case .none:
            return

        case .reportMissingNow:
            let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
            let hasReplacement = refreshed.map { Self.isValidCapabilities($0) } ?? false
            failAttemptOnControlQueue(
                token: token,
                state: .deviceMissing,
                descriptor: refreshed,
                checkImmediateReturn: hasReplacement
            )

        case .notifyReturnIfUnavailable:
            // Already missing/failed: notify only if a meaningfully new/returned device is alive
            // on the restarted daemon (avoid duplicate notifications if an earlier event already
            // observed and reported this exact live device).
            let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
            let returnedCandidate: AudioDeviceDescriptor? = machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, m.latestCommandToken == token else { return nil }
                if let refreshed, Self.isValidCapabilities(refreshed) {
                    if Self.didDeviceMeaningfullyReturn(
                        previous: m.lastKnownDeviceDescriptor,
                        current: refreshed
                    ) {
                        return refreshed
                    }
                    m.lastKnownDeviceDescriptor = refreshed
                    return nil
                } else {
                    m.lastKnownDeviceDescriptor = refreshed
                    return nil
                }
            }
            if let returnedCandidate {
                watchReturnedDeviceOnControlQueue(
                    descriptor: returnedCandidate,
                    expectedToken: token,
                    serviceGeneration: newServiceGeneration
                )
            }
        }
    }

    private func handleDeviceIsAliveChangedOnControlQueue(changedID: AudioObjectID) {
        while true {
            enum AliveTarget {
                case running(ActiveDevice, observedGen: UInt64, observedToken: UInt64)
                case starting(
                    observedGen: UInt64,
                    observedToken: UInt64,
                    observedAttemptID: UInt64?,
                    observedAttemptDeviceID: AudioObjectID?,
                    hasPendingStartAction: Bool
                )
                case unavailable(observedGen: UInt64, observedToken: UInt64, serviceGeneration: UInt64)
                case none
            }

            let target: AliveTarget = machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, let currentToken = m.latestCommandToken else {
                    return .none
                }
                switch m.phase {
                case .running(let active):
                    guard active.descriptor.deviceID == changedID else { return .none }
                    return .running(active, observedGen: m.eventGeneration, observedToken: currentToken)

                case .starting(let phaseToken):
                    if let attempt = m.activeAttempt {
                        let matchesAttempt = attempt.descriptor?.deviceID == changedID
                            || (attempt.descriptor == nil && deviceWatch.watchedDeviceID == changedID)
                        guard matchesAttempt else { return .none }
                        return .starting(
                            observedGen: m.eventGeneration,
                            observedToken: currentToken,
                            observedAttemptID: attempt.id,
                            observedAttemptDeviceID: attempt.descriptor?.deviceID,
                            hasPendingStartAction: false
                        )
                    }
                    guard deviceWatch.watchedDeviceID == changedID else { return .none }
                    return .starting(
                        observedGen: m.eventGeneration,
                        observedToken: currentToken,
                        observedAttemptID: nil,
                        observedAttemptDeviceID: nil,
                        hasPendingStartAction: Self.hasPendingStartActionLocked(token: phaseToken, machine: m)
                    )

                case .deviceMissing, .failed:
                    guard deviceWatch.watchedDeviceID == changedID else { return .none }
                    return .unavailable(
                        observedGen: m.eventGeneration,
                        observedToken: currentToken,
                        serviceGeneration: m.serviceGeneration
                    )

                case .stopped:
                    return .none
                }
            }

            switch target {
            case .none:
                return

            case .unavailable(let observedGen, let observedToken, let serviceGen):
                let alive = backend.isDeviceAlive(deviceID: changedID)
                let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
                let refreshedValid = refreshed.map { Self.isValidCapabilities($0) } ?? false
                let stillSameAlive = alive && refreshedValid && (refreshed?.deviceID == changedID)
                guard !stillSameAlive else { return }

                enum UnavailableAction {
                    case ignore
                    case retry(drainFirst: Bool)
                    case clearDead(replacement: AudioDeviceDescriptor?)
                }

                let action: UnavailableAction = machineLock.withLock { m in
                    guard !m.isTornDown, m.wanted, let currentToken = m.latestCommandToken else {
                        return .ignore
                    }
                    if currentToken != observedToken {
                        if Self.hasPendingStartActionLocked(token: currentToken, machine: m) {
                            return .ignore
                        }
                        return .retry(drainFirst: !m.pendingItems.isEmpty)
                    }
                    if m.eventGeneration != observedGen {
                        return .retry(drainFirst: !m.pendingItems.isEmpty)
                    }
                    switch m.phase {
                    case .deviceMissing, .failed:
                        if let refreshed, refreshedValid, refreshed.deviceID != changedID {
                            return .clearDead(replacement: refreshed)
                        }
                        m.lastKnownDeviceDescriptor = refreshed
                        return .clearDead(replacement: nil)
                    case .stopped, .starting, .running:
                        return .retry(drainFirst: false)
                    }
                }

                switch action {
                case .ignore:
                    return
                case .retry(let drainFirst):
                    if drainFirst {
                        drainPendingItemsOnControlQueue()
                    }
                    continue
                case .clearDead(let replacement):
                    if let replacement {
                        watchReturnedDeviceOnControlQueue(
                            descriptor: replacement,
                            expectedToken: observedToken,
                            serviceGeneration: serviceGen
                        )
                    } else {
                        deviceWatch.clearIfWatching(changedID)
                    }
                    return
                }

            case .starting(
                let observedGen,
                let observedToken,
                let observedAttemptID,
                let observedAttemptDeviceID,
                let hasPendingStartAction
            ):
                let alive = backend.isDeviceAlive(deviceID: changedID)
                let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
                let refreshedValid = refreshed.map { Self.isValidCapabilities($0) } ?? false
                let lost: Bool
                if !alive || !refreshedValid {
                    lost = true
                } else if let refreshed {
                    lost = refreshed.deviceID != changedID
                } else {
                    lost = true
                }
                guard lost else { return }

                enum StartingAliveAction {
                    case ignore
                    case retry(drainFirst: Bool)
                    case reportMissing(token: UInt64, checkReturn: Bool)
                    case clearDeadWatchOnly
                }

                let action: StartingAliveAction = machineLock.withLock { m in
                    guard !m.isTornDown, m.wanted, let currentToken = m.latestCommandToken else {
                        return .ignore
                    }
                    if currentToken != observedToken {
                        if Self.hasPendingStartActionLocked(token: currentToken, machine: m) {
                            return .ignore
                        }
                        return .retry(drainFirst: !m.pendingItems.isEmpty)
                    }
                    if m.eventGeneration != observedGen {
                        return .retry(drainFirst: !m.pendingItems.isEmpty)
                    }
                    if m.activeAttempt?.id != observedAttemptID
                        || m.activeAttempt?.descriptor?.deviceID != observedAttemptDeviceID {
                        return .retry(drainFirst: false)
                    }
                    guard case .starting(let phaseToken) = m.phase, phaseToken == currentToken else {
                        return .ignore
                    }

                    if !refreshedValid || !hasPendingStartAction {
                        // Publish `.deviceMissing` AT ONCE without waiting for a blocked worker.
                        m.activeAttempt = nil
                        m.pendingAttempt = nil
                        m.phase = .deviceMissing(token: currentToken)
                        m.metadata.clearDevice()
                        m.timing = Self.drainTiming
                        return .reportMissing(token: currentToken, checkReturn: refreshedValid)
                    } else {
                        // A newer command superseded the old token, its `.action(.start)` has not yet run,
                        // and a valid replacement device is already live: drop the dead old device's watch
                        // without failing the newer command.
                        return .clearDeadWatchOnly
                    }
                }

                switch action {
                case .ignore:
                    return
                case .retry(let drainFirst):
                    if drainFirst {
                        drainPendingItemsOnControlQueue()
                    }
                    continue
                case .clearDeadWatchOnly:
                    deviceWatch.clearIfWatching(changedID)
                    return
                case .reportMissing(let token, let checkReturn):
                    failAttemptOnControlQueue(
                        token: token,
                        state: .deviceMissing,
                        descriptor: refreshed,
                        checkImmediateReturn: checkReturn
                    )
                    return
                }

            case .running(let active, let observedGen, let observedToken):
                let alive = backend.isDeviceAlive(deviceID: changedID)
                let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)
                let stillValid = alive && (refreshed.map {
                    $0.deviceID == changedID && Self.isValidCapabilities($0)
                } ?? false)
                if stillValid {
                    machineLock.withLock { m in
                        if case .running(var cur) = m.phase,
                           cur.attemptID == active.attemptID,
                           m.eventGeneration == observedGen {
                            cur.eventGeneration = observedGen
                            m.phase = .running(cur)
                        }
                    }
                    return
                }

                enum RunningAliveAction {
                    case ignore
                    case retry(drainFirst: Bool)
                    case detach(ActiveDevice, token: UInt64)
                }

                let action: RunningAliveAction = machineLock.withLock { m in
                    guard !m.isTornDown,
                          m.wanted,
                          let currentToken = m.latestCommandToken,
                          case .running(let cur) = m.phase,
                          cur.attemptID == active.attemptID else {
                        return .ignore
                    }
                    if m.eventGeneration != observedGen {
                        return .retry(drainFirst: !m.pendingItems.isEmpty)
                    }
                    if currentToken != observedToken,
                       Self.hasPendingStartActionLocked(token: currentToken, machine: m) {
                        return .ignore
                    }
                    mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                    m.phase = .deviceMissing(token: currentToken)
                    m.pendingRunningConfirmationToken = nil
                    m.metadata.clearDevice()
                    m.timing = Self.drainTiming
                    return .detach(cur, token: currentToken)
                }

                switch action {
                case .ignore:
                    return
                case .retry(let drainFirst):
                    if drainFirst {
                        drainPendingItemsOnControlQueue()
                    }
                    continue
                case .detach(let cur, let currentToken):
                    cur.unit.stopAndDispose()
                    mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                    deviceWatch.clearIfWatching(cur.descriptor.deviceID)
                    emitStreamEvent(.willStop)

                    let hasReplacement = refreshed.map { Self.isValidCapabilities($0) } ?? false
                    failAttemptOnControlQueue(
                        token: currentToken,
                        state: .deviceMissing,
                        descriptor: refreshed,
                        checkImmediateReturn: hasReplacement
                    )
                    return
                }
            }
        }
    }

    private func handleDeviceListChangedOnControlQueue() {
        while true {
            let observed: (
                gen: UInt64,
                token: UInt64,
                attemptID: UInt64?,
                attemptDeviceID: AudioObjectID?
            )? = machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, let token = m.latestCommandToken else { return nil }
                return (
                    m.eventGeneration,
                    token,
                    m.activeAttempt?.id,
                    m.activeAttempt?.descriptor?.deviceID
                )
            }
            guard let observed else { return }

            let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)

            enum ListAction {
                case rebuild(attemptID: UInt64, expectedEventGeneration: UInt64, target: AudioDeviceDescriptor)
                case lostRunning(ActiveDevice, token: UInt64)
                case lostStarting(token: UInt64, checkReturn: Bool)
                case deviceReturned(descriptor: AudioDeviceDescriptor, token: UInt64, serviceGeneration: UInt64)
                case clearWatch
                case clearSpecificWatch(AudioObjectID)
                case retry(drainFirst: Bool)
                case none
            }

            let action: ListAction = machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, let currentToken = m.latestCommandToken else { return .none }

                if currentToken != observed.token {
                    if Self.hasPendingStartActionLocked(token: currentToken, machine: m) {
                        return .none
                    }
                    return .retry(drainFirst: !m.pendingItems.isEmpty)
                }
                if m.eventGeneration != observed.gen {
                    let hasNewerListEvent = m.pendingItems.contains { item in
                        if case .backendEvent(let queued) = item, queued.event == .deviceListChanged {
                            return true
                        }
                        return false
                    }
                    if hasNewerListEvent {
                        return .none
                    }
                    return .retry(drainFirst: !m.pendingItems.isEmpty)
                }
                if m.activeAttempt?.id != observed.attemptID
                    || m.activeAttempt?.descriptor?.deviceID != observed.attemptDeviceID {
                    return .retry(drainFirst: false)
                }

                if case .running(var active) = m.phase {
                    if let refreshed, Self.isValidCapabilities(refreshed) {
                        if refreshed.deviceID != active.descriptor.deviceID
                            || refreshed.sampleRate != active.descriptor.sampleRate
                            || refreshed.bufferFrameSize != active.descriptor.bufferFrameSize {
                            return .rebuild(
                                attemptID: active.attemptID,
                                expectedEventGeneration: observed.gen,
                                target: refreshed
                            )
                        }
                        if m.eventGeneration == observed.gen {
                            active.eventGeneration = observed.gen
                            m.phase = .running(active)
                        }
                        return .none
                    } else {
                        mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                        m.phase = .deviceMissing(token: currentToken)
                        m.pendingRunningConfirmationToken = nil
                        m.metadata.clearDevice()
                        m.timing = Self.drainTiming
                        return .lostRunning(active, token: currentToken)
                    }
                }

                // Known loss while starting (even with a blocked worker or queued rebuild!)
                // publishes `.deviceMissing` immediately, invalidates the worker, and keeps serialization.
                // Rate/buffer changes keep `deviceWatch` installed across the queued rebuild.
                if case .starting(let phaseToken) = m.phase {
                    if let refreshed, Self.isValidCapabilities(refreshed) {
                        if let attempt = m.activeAttempt, let desc = attempt.descriptor {
                            if refreshed.deviceID != desc.deviceID {
                                m.activeAttempt = nil
                                m.pendingAttempt = nil
                                m.phase = .deviceMissing(token: currentToken)
                                m.metadata.clearDevice()
                                m.timing = Self.drainTiming
                                return .lostStarting(token: currentToken, checkReturn: true)
                            } else if refreshed.sampleRate != desc.sampleRate
                                || refreshed.bufferFrameSize != desc.bufferFrameSize {
                                let isRebuild = attempt.isRebuild
                                m.activeAttempt = nil
                                // Retain `deviceWatch` continuously across the queued rebuild!
                                m.pendingAttempt = isRebuild ? .rebuild(token: currentToken) : .command(token: currentToken)
                                return .none
                            }
                        } else if m.activeAttempt == nil,
                                  let watchedID = deviceWatch.watchedDeviceID,
                                  refreshed.deviceID != watchedID {
                            if !Self.hasPendingStartActionLocked(token: phaseToken, machine: m) {
                                m.pendingAttempt = nil
                                m.phase = .deviceMissing(token: currentToken)
                                m.metadata.clearDevice()
                                m.timing = Self.drainTiming
                                return .lostStarting(token: currentToken, checkReturn: true)
                            } else {
                                return .clearSpecificWatch(watchedID)
                            }
                        }
                        return .none
                    } else {
                        m.activeAttempt = nil
                        m.pendingAttempt = nil
                        m.phase = .deviceMissing(token: currentToken)
                        m.metadata.clearDevice()
                        m.timing = Self.drainTiming
                        return .lostStarting(token: currentToken, checkReturn: false)
                    }
                }

                // Not running and not starting: check for meaningful device return (works even while
                // a previously invalidated worker is still blocked on `openQueue`!).
                if let refreshed, Self.isValidCapabilities(refreshed) {
                    if Self.didDeviceMeaningfullyReturn(
                        previous: m.lastKnownDeviceDescriptor,
                        current: refreshed
                    ) {
                        return .deviceReturned(
                            descriptor: refreshed,
                            token: currentToken,
                            serviceGeneration: m.serviceGeneration
                        )
                    }
                    m.lastKnownDeviceDescriptor = refreshed
                    return .none
                } else {
                    m.lastKnownDeviceDescriptor = refreshed
                    return deviceWatch.watchedDeviceID != nil ? .clearWatch : .none
                }
            }

            switch action {
            case .none:
                return

            case .retry(let drainFirst):
                if drainFirst {
                    drainPendingItemsOnControlQueue()
                }
                continue

            case .clearWatch:
                deviceWatch.clear()
                return

            case .clearSpecificWatch(let deviceID):
                deviceWatch.clearIfWatching(deviceID)
                return

            case .deviceReturned(let descriptor, let token, let serviceGeneration):
                watchReturnedDeviceOnControlQueue(
                    descriptor: descriptor,
                    expectedToken: token,
                    serviceGeneration: serviceGeneration
                )
                return

            case .lostStarting(let token, let checkReturn):
                failAttemptOnControlQueue(
                    token: token,
                    state: .deviceMissing,
                    descriptor: refreshed,
                    checkImmediateReturn: checkReturn
                )
                return

            case .rebuild(let attemptID, let expectedGen, let target):
                switch beginRebuildOnControlQueue(
                    expectedAttemptID: attemptID,
                    expectedEventGeneration: expectedGen,
                    targetDescriptor: target
                ) {
                case .completed:
                    return
                case .eventGenerationChanged:
                    drainPendingItemsOnControlQueue()
                    let stillSameRunning: Bool = machineLock.withLock { m in
                        if case .running(let active) = m.phase, active.attemptID == attemptID {
                            return true
                        }
                        return false
                    }
                    guard stillSameRunning else { return }
                    continue
                }

            case .lostRunning(let active, let token):
                active.unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                deviceWatch.clearIfWatching(active.descriptor.deviceID)
                emitStreamEvent(.willStop)

                failAttemptOnControlQueue(
                    token: token,
                    state: .deviceMissing,
                    descriptor: refreshed,
                    checkImmediateReturn: false
                )
                return
            }
        }
    }

    private func handleDeviceParameterChangedOnControlQueue(changedID: AudioObjectID) {
        while true {
            let observed: (
                gen: UInt64,
                token: UInt64,
                attemptID: UInt64?,
                attemptDeviceID: AudioObjectID?
            )? = machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, let token = m.latestCommandToken else { return nil }
                return (
                    m.eventGeneration,
                    token,
                    m.activeAttempt?.id,
                    m.activeAttempt?.descriptor?.deviceID
                )
            }
            guard let observed else { return }

            let refreshed = backend.findDevice(exactUID: Self.requiredDeviceUID)

            enum ParamAction {
                case rebuild(attemptID: UInt64, expectedEventGeneration: UInt64, target: AudioDeviceDescriptor)
                case lostRunning(ActiveDevice, token: UInt64)
                case lostStarting(token: UInt64)
                case clearSpecificWatch(AudioObjectID)
                case retry(drainFirst: Bool)
                case none
            }

            let action: ParamAction = machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, let currentToken = m.latestCommandToken else { return .none }

                if currentToken != observed.token {
                    if Self.hasPendingStartActionLocked(token: currentToken, machine: m) {
                        return .none
                    }
                    return .retry(drainFirst: !m.pendingItems.isEmpty)
                }
                if m.eventGeneration != observed.gen {
                    return .retry(drainFirst: !m.pendingItems.isEmpty)
                }
                if m.activeAttempt?.id != observed.attemptID
                    || m.activeAttempt?.descriptor?.deviceID != observed.attemptDeviceID {
                    return .retry(drainFirst: false)
                }

                if case .starting(let phaseToken) = m.phase {
                    let matchesActiveAttempt = (m.activeAttempt?.descriptor?.deviceID == changedID)
                    let matchesWatchedPending = (m.activeAttempt == nil && deviceWatch.watchedDeviceID == changedID)
                    if matchesActiveAttempt || matchesWatchedPending {
                        if let refreshed, Self.isValidCapabilities(refreshed), refreshed.deviceID == changedID {
                            if let attempt = m.activeAttempt,
                               let desc = attempt.descriptor,
                               refreshed.sampleRate != desc.sampleRate
                                || refreshed.bufferFrameSize != desc.bufferFrameSize {
                                let isRebuild = attempt.isRebuild
                                m.activeAttempt = nil
                                // Keep `deviceWatch` installed across the queued rebuild
                                // so alive-only losses while the blocked worker winds down are never missed.
                                m.pendingAttempt = isRebuild ? .rebuild(token: currentToken) : .command(token: currentToken)
                            }
                            return .none
                        } else {
                            let refreshedValid = refreshed.map { Self.isValidCapabilities($0) } ?? false
                            let hasPendingStart = !matchesActiveAttempt
                                && Self.hasPendingStartActionLocked(token: phaseToken, machine: m)

                            if !refreshedValid || !hasPendingStart {
                                m.activeAttempt = nil
                                m.pendingAttempt = nil
                                m.phase = .deviceMissing(token: currentToken)
                                m.metadata.clearDevice()
                                m.timing = Self.drainTiming
                                return .lostStarting(token: currentToken)
                            } else {
                                return .clearSpecificWatch(changedID)
                            }
                        }
                    }
                    return .none
                }

                if case .running(var active) = m.phase, active.descriptor.deviceID == changedID {
                    if let refreshed, Self.isValidCapabilities(refreshed) {
                        if refreshed.sampleRate != active.descriptor.sampleRate
                            || refreshed.bufferFrameSize != active.descriptor.bufferFrameSize
                            || refreshed.deviceID != active.descriptor.deviceID {
                            return .rebuild(
                                attemptID: active.attemptID,
                                expectedEventGeneration: observed.gen,
                                target: refreshed
                            )
                        }
                        if m.eventGeneration == observed.gen {
                            active.eventGeneration = observed.gen
                            m.phase = .running(active)
                        }
                        return .none
                    } else {
                        mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                        m.phase = .deviceMissing(token: currentToken)
                        m.pendingRunningConfirmationToken = nil
                        m.metadata.clearDevice()
                        m.timing = Self.drainTiming
                        return .lostRunning(active, token: currentToken)
                    }
                }

                return .none
            }

            switch action {
            case .none:
                return

            case .retry(let drainFirst):
                if drainFirst {
                    drainPendingItemsOnControlQueue()
                }
                continue

            case .clearSpecificWatch(let deviceID):
                deviceWatch.clearIfWatching(deviceID)
                return

            case .lostStarting(let token):
                let hasReplacement = refreshed.map { Self.isValidCapabilities($0) } ?? false
                failAttemptOnControlQueue(
                    token: token,
                    state: .deviceMissing,
                    descriptor: refreshed,
                    checkImmediateReturn: hasReplacement
                )
                return

            case .rebuild(let attemptID, let expectedGen, let target):
                switch beginRebuildOnControlQueue(
                    expectedAttemptID: attemptID,
                    expectedEventGeneration: expectedGen,
                    targetDescriptor: target
                ) {
                case .completed:
                    return
                case .eventGenerationChanged:
                    drainPendingItemsOnControlQueue()
                    let stillSameRunning: Bool = machineLock.withLock { m in
                        if case .running(let active) = m.phase, active.attemptID == attemptID {
                            return true
                        }
                        return false
                    }
                    guard stillSameRunning else { return }
                    continue
                }

            case .lostRunning(let active, let token):
                active.unit.stopAndDispose()
                mic_output_rt_wait_render_quiescent(rtStateBox.raw)
                deviceWatch.clearIfWatching(active.descriptor.deviceID)
                emitStreamEvent(.willStop)

                let hasReplacement = refreshed.map { Self.isValidCapabilities($0) } ?? false
                failAttemptOnControlQueue(
                    token: token,
                    state: .deviceMissing,
                    descriptor: refreshed,
                    checkImmediateReturn: hasReplacement
                )
                return
            }
        }
    }

    private static func isValidCapabilities(_ descriptor: AudioDeviceDescriptor) -> Bool {
        descriptor.isAlive
            && descriptor.outputChannels >= 2
            && descriptor.sampleRate > 0
            && descriptor.streamFormatValid
    }

    private static func didDeviceMeaningfullyReturn(
        previous: AudioDeviceDescriptor?,
        current: AudioDeviceDescriptor
    ) -> Bool {
        guard isValidCapabilities(current) else { return false }
        guard let previous else { return true }
        if !previous.isAlive { return true }
        if previous.deviceID != current.deviceID { return true }
        if !isValidCapabilities(previous) { return true }
        return false
    }

    // MARK: - Drain Timer Lifecycle

    private func isActivelyRenderingOnDevice() -> Bool {
        machineLock.withLock { m in
            if case .running = m.phase { return true }
            // Keep drain suppressed until any detached running unit queued in `pendingItems`
            // has stopped and emitted its balancing `.willStop`.
            return m.pendingItems.contains { item in
                switch item {
                case .action(.stop(_, let unitToStop)), .action(.start(_, let unitToStop)):
                    return unitToStop?.emitWillStop == true
                case .backendEvent:
                    return false
                }
            }
        }
    }

    private func syncDrainTimerOnControlQueue() {
        let tornDown = machineLock.withLock { $0.isTornDown }
        if tornDown {
            stopDrainTimerIfActiveOnControlQueue(emitWillStop: false)
            return
        }

        let hasPullNow = pullStateLock.withLock { $0 }
        if hasPullNow && !isActivelyRenderingOnDevice() && !suppressDrainForCommit {
            ensureDrainTimerRunningOnControlQueue()
        } else if !hasPullNow {
            stopDrainTimerIfActiveOnControlQueue(emitWillStop: true)
        }
    }

    private func ensureDrainTimerRunningOnControlQueue() {
        guard !isDraining else { return }

        machineLock.withLock { m in
            if case .running = m.phase {
                return
            }
            m.timing = Self.drainTiming
        }

        // Deliver `.willStart(..., onDevice: false)` before arming the drain timer.
        emitStreamEvent(.willStart(Self.drainTiming, onDevice: false))

        // Recheck in case `onStreamEvent` detached the pull or tore down `self`.
        let tornDown = machineLock.withLock { $0.isTornDown }
        let hasPullNow = pullStateLock.withLock { $0 }
        guard hasPullNow && !tornDown && !isActivelyRenderingOnDevice() && !suppressDrainForCommit else {
            if !tornDown {
                emitStreamEvent(.willStop)
            }
            return
        }

        let generation = nextDrainGeneration
        nextDrainGeneration &+= 1
        if nextDrainGeneration == 0 {
            nextDrainGeneration = 1
        }
        mic_output_rt_set_drain_generation(rtStateBox.raw, generation)
        mic_output_rt_set_drain_enabled(rtStateBox.raw, true)

        // Preserve real-time cadence across handoffs so rapid device/drain transitions cannot starve the pull.
        let nowNs = mic_output_rt_now_ns(rtStateBox.raw)
        let lastPullNs = mic_output_rt_last_pull_ns(rtStateBox.raw)
        let intervalNs = UInt64(drainIntervalMs) * 1_000_000
        let initialDelayNs: UInt64
        if lastPullNs == 0 || nowNs <= lastPullNs {
            initialDelayNs = intervalNs
        } else {
            let elapsedNs = nowNs - lastPullNs
            initialDelayNs = elapsedNs >= intervalNs ? 0 : (intervalNs - elapsedNs)
        }

        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: drainQueue)
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(initialDelayNs)),
            repeating: .milliseconds(drainIntervalMs),
            leeway: .milliseconds(1)
        )
        let rtStateBox = self.rtStateBox
        timer.setEventHandler {
            // Lock-free stale tick check; DispatchSourceTimer coalesces missed periods so we skip them.
            _ = mic_output_rt_drain_tick_for_generation(
                rtStateBox.raw,
                BlackHoleOutput.drainFramesPerTick,
                generation
            )
        }
        drainTimer = timer
        isDraining = true
        timer.resume()
    }

    private func stopDrainTimerIfActiveOnControlQueue(emitWillStop: Bool) {
        guard isDraining else { return }
        isDraining = false

        mic_output_rt_set_drain_generation(rtStateBox.raw, 0)
        mic_output_rt_set_drain_enabled(rtStateBox.raw, false)
        if let timer = drainTimer {
            timer.setEventHandler {}
            timer.cancel()
            drainTimer = nil
        }
        // Drain queue is serial and never calls back into controlQueue, so this barrier
        // guarantees any in-flight drain tick has completely returned.
        drainQueue.sync {}

        if emitWillStop {
            emitStreamEvent(.willStop)
        }
    }

    // MARK: - Ordered State & Stream Event Publication

    private func publishStateLocked(token: UInt64, state: OutputState, machine m: inout Machine) {
        guard !m.isTornDown, m.latestCommandToken == token else { return }
        m.reportedState = state
        if m.lastNotifiedToken == token && m.lastNotifiedState == state {
            return
        }
        m.lastNotifiedToken = token
        m.lastNotifiedState = state
        let publishedNs = DispatchTime.now().uptimeNanoseconds
        enqueueNotificationLocked(.state(token, state, publishedNs: publishedNs), machine: &m)
    }

    private func enqueueDeviceReturnedLocked(machine m: inout Machine) {
        let enqueuedNs = DispatchTime.now().uptimeNanoseconds
        enqueueNotificationLocked(.deviceReturned(enqueuedNs: enqueuedNs), machine: &m)
    }

    private func enqueueNotificationLocked(_ notification: Notification, machine m: inout Machine) {
        guard !m.isTornDown else { return }
        m.pendingNotifications.append(notification)
        if !m.drainingNotifications {
            m.drainingNotifications = true
            callbackQueue.async { [weak self] in
                self?.drainNotifications()
            }
        }
    }

    private func drainNotifications() {
        while true {
            let next: (
                Notification,
                (@Sendable (TestingPublishedNotification) -> Void)?,
                (@Sendable (UInt64, OutputState) -> Void)?,
                (@Sendable () -> Void)?
            )? = machineLock.withLock { m in
                guard !m.isTornDown, !m.pendingNotifications.isEmpty else {
                    m.drainingNotifications = false
                    return nil
                }
                let item = m.pendingNotifications.removeFirst()
                return (item, m.testingOnPublishedNotification, m.onState, m.onDeviceReturned)
            }

            guard let (notification, testingObserver, onStateHandler, onDeviceReturnedHandler) = next else {
                return
            }

            switch notification {
            case .state(let token, let state, let publishedNs):
                testingObserver?(.state(token: token, state: state, publishedNs: publishedNs))
                onStateHandler?(token, state)
            case .deviceReturned(let enqueuedNs):
                testingObserver?(.deviceReturned(enqueuedNs: enqueuedNs))
                onDeviceReturnedHandler?()
            }
        }
    }

    private func emitStreamEvent(_ event: StreamEvent) {
        let handler: (@Sendable (StreamEvent) -> Void)? = machineLock.withLock { m in
            guard !m.isTornDown else { return nil }
            return m.onStreamEvent
        }
        handler?(event)
    }
}
