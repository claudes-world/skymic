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
            #if DEBUG
            OutputResourceAccounting.shared.pullUninstalled()
            #endif
        }
        mic_output_rt_state_destroy(raw)
    }
}

/// Guarantees an internal lifecycle completion signal fires at most once (and always once by deinit).
private final class OnceSignal: @unchecked Sendable {
    private let callbackLock: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    init(_ callback: (@Sendable () -> Void)?) {
        self.callbackLock = OSAllocatedUnfairLock(initialState: callback)
    }

    func fire() {
        let cb = callbackLock.withLock { current -> (@Sendable () -> Void)? in
            let existing = current
            current = nil
            return existing
        }
        cb?()
    }

    deinit {
        fire()
    }
}

/// Owned resource representing a single opened `OutputUnitHandle`.
///
/// Invariants (R3):
/// - Identified by its own `attemptID` and object identity, never by `deviceID` alone.
/// - Disposed through one idempotent path (`dispose()`), retaining `RTStateBox` until
///   `stopAndDispose()` and `mic_output_rt_wait_render_quiescent()` finish.
private final class UnitResource: @unchecked Sendable {
    let unit: any OutputUnitHandle

    private let rtStateBox: RTStateBox
    private let disposed = OSAllocatedUnfairLock<Bool>(initialState: false)

    init(
        unit: any OutputUnitHandle,
        rtStateBox: RTStateBox
    ) {
        self.unit = unit
        self.rtStateBox = rtStateBox
    }

    func dispose() {
        let shouldDispose = disposed.withLock { alreadyDisposed -> Bool in
            guard !alreadyDisposed else { return false }
            alreadyDisposed = true
            return true
        }
        guard shouldDispose else { return }
        mic_output_rt_set_render_enabled(rtStateBox.raw, false)
        unit.stopAndDispose()
        mic_output_rt_wait_render_quiescent(rtStateBox.raw)
    }

    deinit {
        dispose()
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
    public static let requiredDeviceUID = KnownOutputDevices.blackHole2ch.uid
    public static let preferredDeviceUIDs: [String] = KnownOutputDevices.orderedUIDs
    public static let clientFormat = PCMFormat(sampleRate: 48_000, channels: 2)
    public static let drainIntervalMs: Int = 10
    public static let drainFramesPerTick: UInt32 = 480
    public static let drainTiming = StreamTiming(
        clientFormat,
        buffer: Double(drainFramesPerTick) / clientFormat.sampleRate,
        latency: 0.0
    )
    /// Watchdog poll interval (1 s) and stall threshold (2 s) measured on `CLOCK_UPTIME_RAW`,
    /// which does not advance during macOS system sleep.
    public static let watchdogIntervalNs: UInt64 = 1_000_000_000
    public static let watchdogStallThresholdNs: UInt64 = 2_000_000_000
    /// Bounded recheck interval (5 s) active ONLY while running on a fallback device or while
    /// no usable preferred device is active, allowing capability recovery without a device-list event.
    public static let preferredRecheckIntervalNs: UInt64 = 5_000_000_000

    // MARK: - Testing Diagnostics Types

    internal enum TestingPublishedNotification: Sendable {
        case state(token: UInt64, state: OutputState, publishedNs: UInt64, machineSeq: UInt64)
        case deviceReturned(enqueuedNs: UInt64, machineSeq: UInt64)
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

    // MARK: - Shared Boundary Types (synchronized via `machineLock`)

    private enum Notification: Sendable {
        case state(UInt64, OutputState, publishedNs: UInt64, machineSeq: UInt64)
        case deviceReturned(token: UInt64, serviceGeneration: UInt64, enqueuedNs: UInt64, machineSeq: UInt64)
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
        let resource: UnitResource
        let emitWillStop: Bool
    }

    private enum ControlAction: @unchecked Sendable {
        case stop(token: UInt64, unitToStop: UnitToStop?)
        case start(token: UInt64)
    }

    private enum ControlItem: @unchecked Sendable {
        case action(ControlAction)
        case backendEvent(BackendEvent)
    }

    private struct ActiveDevice: @unchecked Sendable {
        let attemptID: UInt64
        var token: UInt64
        var eventGeneration: UInt64
        let unitResource: UnitResource
        let descriptor: AudioDeviceDescriptor
    }

    private enum Phase: @unchecked Sendable {
        case stopped
        case starting(token: UInt64)
        case running(ActiveDevice)
        /// A previously `.running` unit has been detached on `controlQueue` due to device loss
        /// or daemon restart and is finishing teardown / `.willStop` before `reconcile()`
        /// publishes `.deviceMissing` (or `.failed` on listener-reinstall error).
        case detachingRunningLoss(token: UInt64, willStopPending: Bool)
        case deviceMissing(token: UInt64)
        case failed(token: UInt64, reason: String)
    }

    // MARK: - Worker Result Types (R1: workers return pure results carrying attempt/token/gen/deviceID)

    private enum OpenWorkerOutcome: @unchecked Sendable {
        case readyToCommit(unitResource: UnitResource, descriptor: AudioDeviceDescriptor)
        case cancelled
        case needsRebuild
        case postStartDeviceLost(liveDescriptor: AudioDeviceDescriptor?)
        case unboundFailure(reason: String)
        case backendError(Error)

        func cleanupResources() {
            if case .readyToCommit(let unitResource, _) = self {
                unitResource.dispose()
            }
        }
    }

    private enum WorkerResult: @unchecked Sendable {
        case found(
            attemptID: UInt64,
            token: UInt64,
            serviceGeneration: UInt64,
            eventGeneration: UInt64,
            descriptor: AudioDeviceDescriptor?,
            completion: OnceSignal
        )
        case watchInstalled(
            attemptID: UInt64,
            token: UInt64,
            serviceGeneration: UInt64,
            deviceID: AudioObjectID,
            eventGeneration: UInt64,
            result: Result<ListenerResource, Error>,
            completion: OnceSignal
        )
        case livenessRead(
            attemptID: UInt64,
            token: UInt64,
            serviceGeneration: UInt64,
            deviceID: AudioObjectID,
            registrationID: UInt64,
            eventGeneration: UInt64,
            alive: Bool,
            completion: OnceSignal
        )
        case openFinished(
            attemptID: UInt64,
            token: UInt64,
            serviceGeneration: UInt64,
            deviceID: AudioObjectID,
            eventGeneration: UInt64,
            isRebuild: Bool,
            outcome: OpenWorkerOutcome,
            completion: OnceSignal
        )

        func cleanupAndComplete() {
            switch self {
            case .found(_, _, _, _, _, let completion):
                completion.fire()
            case .watchInstalled(_, _, _, _, _, let result, let completion):
                if case .success(let resource) = result {
                    resource.remove()
                }
                completion.fire()
            case .livenessRead(_, _, _, _, _, _, _, let completion):
                completion.fire()
            case .openFinished(_, _, _, _, _, _, let outcome, let completion):
                outcome.cleanupResources()
                completion.fire()
            }
        }
    }

    /// Thin cross-thread state shared between callers (`setRunning`/`stopAndWait`/`state`),
    /// HAL event ingestion (`enqueueBackendEvent`), open-worker pre-start gate (`beforeHardwareStart`),
    /// and `controlQueue`.
    /// NEVER held across backend I/O, `onStreamEvent`, `onState`, or `drainQueue.sync`.
    private struct SharedState: @unchecked Sendable {
        var isTornDown: Bool = false

        var latestCommandToken: UInt64? = nil
        var wanted: Bool = false

        var phase: Phase = .stopped
        var pendingRunningConfirmationToken: UInt64? = nil

        var pendingItems: [ControlItem] = []
        var pendingWorkerResults: [WorkerResult] = []
        var controlDrainScheduled: Bool = false
        var processingBackendEventDepth: Int = 0

        /// Incremented atomically under `machineLock` on every accepted `BackendEvent`.
        var eventGeneration: UInt64 = 0
        /// Mirrored from `controlQueue` so stale-generation device events can be filtered early.
        var serviceGeneration: UInt64 = 0

        /// Non-nil ONLY for the single `open` attempt currently permitted to call hardware start.
        var permittedOpenAttemptID: UInt64? = nil
        /// Non-nil while an `open` worker is executing on `openQueue` (enforces max 1 open worker).
        var runningOpenWorkerAttemptID: UInt64? = nil
        /// True when `.starting` is waiting for a stale blocked `open` worker to exit `openQueue`.
        var hasPendingOpen: Bool = false
        /// Number of probe tasks (`find`, `installWatch`, `readAlive`) currently in flight.
        var inFlightProbeTaskCount: Int = 0

        var hasStartedOnDeviceSinceStop: Bool = false
        var shouldResetStatsOnNextStart: Bool = true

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
        var testingBeforePreOpenWatchHook: (@Sendable (AudioObjectID) -> Void)? = nil
        var testingBeforeTerminalPublishLockHook: (@Sendable () -> Void)? = nil
        var testingOnDeferredWatchInstallCollision: (@Sendable (AudioObjectID, UInt64) -> Void)? = nil
        var testingOnWorkerBegin: (@Sendable (UInt64) -> Void)? = nil
        var testingOnWorkerEnd: (@Sendable (UInt64) -> Void)? = nil
        var testingOnProbeTaskBegin: (@Sendable () -> Void)? = nil
        var testingOnProbeTaskEnd: (@Sendable () -> Void)? = nil
        var testingOnDeinitCompleted: (@Sendable () -> Void)? = nil
        var testingOnPublishedNotification: (@Sendable (TestingPublishedNotification) -> Void)? = nil
        var testingOnCommandAccepted: (@Sendable (UInt64, Bool) -> Void)? = nil
        var testingOnBackendEventAccepted: (@Sendable (BackendEvent, UInt64, Bool) -> Void)? = nil
        var testingOnDeinitSnapshot: (@Sendable (TestingStateSnapshot) -> Void)? = nil
        var testingMachineSeq: UInt64 = 0
    }

    // MARK: - Control-Queue-Only State (R1: Single Owner)

    private struct ConfirmedDiscovery: Equatable {
        let serviceGeneration: UInt64
        let eventGeneration: UInt64
        let descriptor: AudioDeviceDescriptor?
    }

    private struct ConfirmedLiveness: Equatable {
        let serviceGeneration: UInt64
        let eventGeneration: UInt64
        let registrationID: UInt64
        let deviceID: AudioObjectID
        let alive: Bool
    }

    private struct ReportedReturn: Equatable {
        let serviceGeneration: UInt64
        let descriptor: AudioDeviceDescriptor
    }

    private struct FailedDescriptorRecord: Equatable {
        let serviceGeneration: UInt64
        let deviceID: AudioObjectID
        let failedWhileUsable: Bool
    }

    private struct DeadLivenessRecord: Equatable {
        let serviceGeneration: UInt64
        let eventGeneration: UInt64
        let deviceID: AudioObjectID
    }

    private struct PendingFailureCheck {
        let deviceID: AudioObjectID
        let reason: String
        let alwaysFail: Bool
    }

    private struct InFlightFind {
        let attemptID: UInt64
        let token: UInt64
        let serviceGeneration: UInt64
        let eventGeneration: UInt64
    }

    private struct InFlightAliveRead {
        let attemptID: UInt64
        let token: UInt64
        let target: WatchTarget
        let registrationID: UInt64
        let eventGeneration: UInt64
    }

    private struct InFlightOpen {
        let attemptID: UInt64
        let token: UInt64
        let serviceGeneration: UInt64
        let descriptor: AudioDeviceDescriptor
        let eventGeneration: UInt64
    }

    /// Exclusively owned and mutated by `controlQueue` (R1).
    private struct ControllerState {
        var serviceGeneration: UInt64 = 0
        var nextAttemptID: UInt64 = 1
        var currentAttemptID: UInt64 = 1

        var confirmedDiscovery: ConfirmedDiscovery? = nil
        var confirmedLiveness: ConfirmedLiveness? = nil
        var reportedReturn: ReportedReturn? = nil
        var failedDescriptor: FailedDescriptorRecord? = nil
        var lastDeadLivenessCheck: DeadLivenessRecord? = nil

        var chosenDeviceID: AudioObjectID? = nil
        var isRebuildStarting: Bool = false
        var needsMissingAfterServiceRestart: Bool = false
        var detachedWatchdogFailure: (deviceID: AudioObjectID, reason: String)? = nil
        var needsAliveCheckDeviceID: AudioObjectID? = nil
        var pendingFailureCheck: PendingFailureCheck? = nil
        var postStartLostDeviceID: AudioObjectID? = nil

        var inFlightFind: InFlightFind? = nil
        var inFlightAliveRead: InFlightAliveRead? = nil
        var inFlightOpen: InFlightOpen? = nil

        mutating func allocateAttemptID() -> UInt64 {
            let id = nextAttemptID
            nextAttemptID &+= 1
            if nextAttemptID == 0 {
                nextAttemptID = 1
            }
            currentAttemptID = id
            return id
        }

        mutating func clearProbeObservations() {
            confirmedDiscovery = nil
            confirmedLiveness = nil
            lastDeadLivenessCheck = nil
            inFlightFind = nil
            inFlightAliveRead = nil
        }

        mutating func clearSessionTracking() {
            chosenDeviceID = nil
            isRebuildStarting = false
            reportedReturn = nil
            failedDescriptor = nil
        }

        mutating func resetForCommandOrRestart(clearSession: Bool) {
            clearProbeObservations()
            reportedReturn = nil
            failedDescriptor = nil
            pendingFailureCheck = nil
            postStartLostDeviceID = nil
            needsAliveCheckDeviceID = nil
            detachedWatchdogFailure = nil
            if clearSession {
                chosenDeviceID = nil
                isRebuildStarting = false
                needsMissingAfterServiceRestart = false
            }
        }
    }

    // MARK: - Queues & Dependencies

    private let backend: any OutputBackend
    private let rtStateBox: RTStateBox
    private let drainIntervalMs: Int
    public let preferredDeviceUIDs: [String]
    private let watchdogIntervalNs: UInt64
    private let watchdogStallThresholdNs: UInt64
    private let watchdogNowNs: @Sendable () -> UInt64
    private let watchdogCallbackCount: (@Sendable () -> UInt64)?
    private let preferredRecheckIntervalNs: UInt64

    private struct SendableWorkerAttemptKey: @unchecked Sendable {
        let key = DispatchSpecificKey<UInt64>()
    }

    private static let workerAttemptKey = SendableWorkerAttemptKey()

    /// Non-nil strictly while executing inside a specific `openQueue` worker attempt,
    /// allowing tests to attribute open-worker observations to the exact attempt ID.
    internal static var testingCurrentWorkerAttemptID: UInt64? {
        DispatchQueue.getSpecific(key: workerAttemptKey.key)
    }

    /// Instance-unique key marking `controlQueue` so `deinit` and reentrant calls never trap.
    private let controlQueueKey = DispatchSpecificKey<UInt8>()

    /// Single owner queue for watch state, desired device, reported descriptor, observations,
    /// resource retirement, drain timer, and level-triggered reconciliation (R1 + R2).
    private let controlQueue = DispatchQueue(
        label: "do.claude.skymic.micoutput.control",
        qos: .userInitiated
    )

    /// Concurrent worker queue for pure async `find`, `installWatch`, and `readAlive` calls.
    /// Keeps `controlQueue` responsive even if a listener install or discovery call blocks, and
    /// allows a new-generation target to install concurrently while a stale target is blocked.
    private let probeQueue = DispatchQueue(
        label: "do.claude.skymic.micoutput.probe",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Serial worker queue for potentially blocking Core Audio `openUnit` + `unit.start()` calls.
    /// Combined with `inFlightOpen`, enforces zero overlapping open attempts.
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

    private let machineLock = OSAllocatedUnfairLock<SharedState>(initialState: SharedState())

    // Owned EXCLUSIVELY by `controlQueue` (R1).
    private let deviceWatch = DeviceWatch()
    private var controller = ControllerState()
    private var hasPull: Bool = false
    private var isDraining: Bool = false
    private var drainTimer: DispatchSourceTimer?
    private var nextDrainGeneration: UInt64 = 1
    private var systemListenersInstalledGeneration: UInt64? = nil
    private var suppressDrainForCommit: Bool = false
    private var watchdogTimer: DispatchSourceTimer?
    private var watchdogAttemptID: UInt64? = nil
    private var watchdogLastCallbackCount: UInt64 = 0
    private var watchdogLastProgressNs: UInt64 = 0
    private var preferredRecheckTimer: DispatchSourceTimer?
    private var preferredRecheckInFlight: Bool = false

    // MARK: - Init & Deinit

    public convenience init() {
        self.init(
            backend: CoreAudioOutputBackend(),
            drainIntervalMs: Self.drainIntervalMs,
            preferredDeviceUIDs: Self.preferredDeviceUIDs
        )
    }

    public convenience init(preferredDeviceUIDs: [String]) {
        self.init(
            backend: CoreAudioOutputBackend(),
            drainIntervalMs: Self.drainIntervalMs,
            preferredDeviceUIDs: preferredDeviceUIDs
        )
    }

    internal init(
        backend: any OutputBackend,
        drainIntervalMs: Int = 10,
        preferredDeviceUIDs: [String] = BlackHoleOutput.preferredDeviceUIDs,
        watchdogIntervalNs: UInt64 = BlackHoleOutput.watchdogIntervalNs,
        watchdogStallThresholdNs: UInt64 = BlackHoleOutput.watchdogStallThresholdNs,
        watchdogNowNs: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
        watchdogCallbackCount: (@Sendable () -> UInt64)? = nil,
        preferredRecheckIntervalNs: UInt64 = BlackHoleOutput.preferredRecheckIntervalNs
    ) {
        self.backend = backend
        self.drainIntervalMs = max(1, drainIntervalMs)
        self.preferredDeviceUIDs = preferredDeviceUIDs
        self.watchdogIntervalNs = max(1_000_000, watchdogIntervalNs)
        self.watchdogStallThresholdNs = max(1_000_000, watchdogStallThresholdNs)
        self.watchdogNowNs = watchdogNowNs
        self.watchdogCallbackCount = watchdogCallbackCount
        self.preferredRecheckIntervalNs = max(5_000_000, preferredRecheckIntervalNs)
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
            m.testingBeforePreOpenWatchHook = nil
            m.testingBeforeTerminalPublishLockHook = nil
            m.testingOnDeferredWatchInstallCollision = nil
            m.testingOnPublishedNotification = nil
            m.isTornDown = true
            m.wanted = false
            m.latestCommandToken = UInt64.max
            m.permittedOpenAttemptID = nil
            m.hasPendingOpen = false
            m.pendingRunningConfirmationToken = nil
            m.onState = nil
            m.onStreamEvent = nil
            m.onDeviceReturned = nil
            m.pendingNotifications.removeAll()
            return cb
        }

        // If the owner dropped its last reference during a controlQueue callback,
        // execute teardown directly on this queue instead of trapping in dispatch_sync.
        if DispatchQueue.getSpecific(key: controlQueueKey) != nil {
            teardownOnControlQueue()
        } else {
            controlQueue.sync {
                teardownOnControlQueue()
            }
        }

        onDeinitCompleted?()
    }

    private func teardownOnControlQueue() {
        hasPull = false
        suppressDrainForCommit = false
        stopPreferredRecheckTimerOnControlQueue()
        stopWatchdogOnControlQueue()
        stopDrainTimerIfActiveOnControlQueue(emitWillStop: false)

        let (unitsToStop, queuedResults): ([UnitResource], [WorkerResult]) = machineLock.withLock { m in
            var units: [UnitResource] = []

            if case .running(let active) = m.phase {
                units.append(active.unitResource)
                m.phase = .stopped
            }

            for item in m.pendingItems {
                if case .action(.stop(_, let unitToStop?)) = item {
                    units.append(unitToStop.resource)
                }
            }
            m.pendingItems.removeAll()

            let results = m.pendingWorkerResults
            m.pendingWorkerResults.removeAll()

            m.permittedOpenAttemptID = nil
            m.hasPendingOpen = false
            m.pendingRunningConfirmationToken = nil
            m.metadata.clearDevice()
            return (units, results)
        }

        for unitResource in unitsToStop {
            unitResource.dispose()
        }

        for result in queuedResults {
            result.cleanupAndComplete()
        }

        deviceWatch.close()
        removeSystemListenersOnControlQueue()

        let oldPtr = mic_output_rt_replace_pull(rtStateBox.raw, nil)
        if let oldPtr {
            Unmanaged<PullBox>.fromOpaque(oldPtr).release()
            #if DEBUG
            OutputResourceAccounting.shared.pullUninstalled()
            #endif
        }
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
    /// While a pull is attached and the device is not actively rendering (including while opening,
    /// starting, or rebuilding), the 10 ms drain timer advances the pull; detaching (`nil`) cancels
    /// and quiesces the timer first.
    public func replacePull(_ pull: PlayoutPull?) {
        let work = {
            if let pull {
                let newPtr = Unmanaged.passRetained(PullBox(pull)).toOpaque()
                let oldPtr = mic_output_rt_replace_pull(self.rtStateBox.raw, newPtr)
                if let oldPtr {
                    Unmanaged<PullBox>.fromOpaque(oldPtr).release()
                } else {
                    #if DEBUG
                    OutputResourceAccounting.shared.pullInstalled()
                    #endif
                }
                self.hasPull = true
                self.syncDrainTimerOnControlQueue()
            } else {
                self.hasPull = false
                // the protocol: cancel drain tick before detaching the pull.
                self.stopDrainTimerIfActiveOnControlQueue(emitWillStop: true)
                let oldPtr = mic_output_rt_replace_pull(self.rtStateBox.raw, nil)
                if let oldPtr {
                    Unmanaged<PullBox>.fromOpaque(oldPtr).release()
                    #if DEBUG
                    OutputResourceAccounting.shared.pullUninstalled()
                    #endif
                }
            }
        }

        if DispatchQueue.getSpecific(key: controlQueueKey) != nil {
            work()
        } else {
            controlQueue.sync(execute: work)
        }
    }

    /// Synchronous standalone drain teardown used by the linked Mac app during shutdown.
    /// Delegates to `replacePull(nil)`, which synchronously cancels/quiesces any drain timer,
    /// emits `.willStop`, and detaches the C pull slot on `controlQueue`.
    public func detachPullAndWait() {
        replacePull(nil)
    }

    /// Serializes start/stop commands by strictly increasing `token` and returns immediately.
    /// Token acceptance and control-action submission happen atomically under `machineLock`,
    /// preserving exact acceptance order even under concurrent callers.
    public func setRunning(_ running: Bool, token: UInt64) {
        let shouldDispatch: Bool = machineLock.withLock { m in
            guard acceptCommandLocked(running: running, token: token, state: &m) else {
                return false
            }
            return claimControlDrainLocked(&m)
        }
        if shouldDispatch {
            dispatchControlDrain()
        }
    }

    /// Stops output using `token` and waits for the control queue to quiesce any active device unit.
    /// Serialized atomically with `setRunning`, and never blocks on a stuck background worker.
    public func stopAndWait(token: UInt64) {
        let accepted: Bool = machineLock.withLock { m in
            acceptCommandLocked(running: false, token: token, state: &m)
        }
        guard accepted else { return }

        if DispatchQueue.getSpecific(key: controlQueueKey) != nil {
            return
        }

        controlQueue.sync {
            drainControlQueue()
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

    // MARK: - Internal Testing Hooks

    internal var testingRTState: MicOutputRTStateRef {
        rtStateBox.raw
    }

    internal var testingIsOpenWorkerBusy: Bool {
        machineLock.withLock { $0.runningOpenWorkerAttemptID != nil }
    }

    internal var testingHasPendingAttempt: Bool {
        machineLock.withLock { $0.hasPendingOpen }
    }

    internal var testingPendingReturnNotificationCount: Int {
        machineLock.withLock { m in
            m.pendingNotifications.reduce(0) { count, item in
                if case .deviceReturned = item { return count + 1 }
                return count
            }
        }
    }

    internal var testingIsDrainingNotifications: Bool {
        machineLock.withLock { $0.drainingNotifications }
    }

    internal var testingIsQuiescent: Bool {
        machineLock.withLock { m in
            m.runningOpenWorkerAttemptID == nil
                && m.inFlightProbeTaskCount == 0
                && m.pendingItems.isEmpty
                && m.pendingWorkerResults.isEmpty
                && !m.controlDrainScheduled
                && m.processingBackendEventDepth == 0
                && m.pendingRunningConfirmationToken == nil
                && m.pendingNotifications.isEmpty
                && !m.drainingNotifications
        }
    }

    internal var testingBeforeBeginRebuildHook: (@Sendable () -> Void)? {
        get { machineLock.withLock { $0.testingBeforeBeginRebuildHook } }
        set { machineLock.withLock { $0.testingBeforeBeginRebuildHook = newValue } }
    }

    internal var testingBeforePreOpenWatchHook: (@Sendable (AudioObjectID) -> Void)? {
        get { machineLock.withLock { $0.testingBeforePreOpenWatchHook } }
        set { machineLock.withLock { $0.testingBeforePreOpenWatchHook = newValue } }
    }

    internal var testingBeforeTerminalPublishLockHook: (@Sendable () -> Void)? {
        get { machineLock.withLock { $0.testingBeforeTerminalPublishLockHook } }
        set { machineLock.withLock { $0.testingBeforeTerminalPublishLockHook = newValue } }
    }

    internal var testingOnDeferredWatchInstallCollision: (@Sendable (AudioObjectID, UInt64) -> Void)? {
        get { machineLock.withLock { $0.testingOnDeferredWatchInstallCollision } }
        set { machineLock.withLock { $0.testingOnDeferredWatchInstallCollision = newValue } }
    }

    internal var testingOnWorkerBegin: (@Sendable (UInt64) -> Void)? {
        get { machineLock.withLock { $0.testingOnWorkerBegin } }
        set { machineLock.withLock { $0.testingOnWorkerBegin = newValue } }
    }

    internal var testingOnWorkerEnd: (@Sendable (UInt64) -> Void)? {
        get { machineLock.withLock { $0.testingOnWorkerEnd } }
        set { machineLock.withLock { $0.testingOnWorkerEnd = newValue } }
    }

    internal var testingOnProbeTaskBegin: (@Sendable () -> Void)? {
        get { machineLock.withLock { $0.testingOnProbeTaskBegin } }
        set { machineLock.withLock { $0.testingOnProbeTaskBegin = newValue } }
    }

    internal var testingOnProbeTaskEnd: (@Sendable () -> Void)? {
        get { machineLock.withLock { $0.testingOnProbeTaskEnd } }
        set { machineLock.withLock { $0.testingOnProbeTaskEnd = newValue } }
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

    internal var testingOnBackendEventAccepted: (@Sendable (BackendEvent, UInt64, Bool) -> Void)? {
        get { machineLock.withLock { $0.testingOnBackendEventAccepted } }
        set { machineLock.withLock { $0.testingOnBackendEventAccepted = newValue } }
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

    private static func makeTestingStateSnapshotLocked(_ m: SharedState) -> TestingStateSnapshot {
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
            deferredHasEvent = (m.eventGeneration != active.eventGeneration)
                || !m.pendingItems.isEmpty
                || m.processingBackendEventDepth > 0
                || m.inFlightProbeTaskCount > 0
        case .detachingRunningLoss(let t, _):
            phaseToken = t
            deferredHasEvent = true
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

    // MARK: - Synchronous Public Command Acceptance (under `machineLock`)

    private func acceptCommandLocked(running: Bool, token: UInt64, state m: inout SharedState) -> Bool {
        guard !m.isTornDown else { return false }
        if let latest = m.latestCommandToken, token <= latest {
            return false
        }

        m.latestCommandToken = token
        m.wanted = running
        m.testingOnCommandAccepted?(token, running)

        if running {
            // Keep an already-running bound unit uninterrupted across grace periods / token updates.
            // If an external event or probe re-check is pending, defer publishing `(token, .running)`
            // until `controlQueue` confirms the active unit survived (R2).
            if case .running(var active) = m.phase {
                active.token = token
                m.phase = .running(active)
                if m.eventGeneration == active.eventGeneration
                    && m.pendingItems.isEmpty
                    && m.processingBackendEventDepth == 0
                    && m.inFlightProbeTaskCount == 0 {
                    m.pendingRunningConfirmationToken = nil
                    publishStateLocked(token: token, state: .running, state: &m)
                } else {
                    m.pendingRunningConfirmationToken = token
                }
                return true
            }

            if case .detachingRunningLoss(_, let willStopPending) = m.phase {
                m.phase = .detachingRunningLoss(token: token, willStopPending: willStopPending)
                m.pendingRunningConfirmationToken = token
                return true
            }

            // Immediately invalidate any in-flight open attempt's commit permission;
            // `controlQueue` owns watch, desired device, observations, and worker launching (R1).
            m.permittedOpenAttemptID = nil
            m.hasPendingOpen = false
            m.pendingRunningConfirmationToken = nil

            m.phase = .starting(token: token)
            publishStateLocked(token: token, state: .starting, state: &m)
            m.pendingItems.append(.action(.start(token: token)))
            return true
        } else {
            m.permittedOpenAttemptID = nil
            m.hasPendingOpen = false
            m.pendingRunningConfirmationToken = nil

            var unitToStop: UnitToStop? = nil
            if case .running(let active) = m.phase {
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                unitToStop = UnitToStop(resource: active.unitResource, emitWillStop: true)
            }

            m.phase = .stopped
            m.hasStartedOnDeviceSinceStop = false
            m.shouldResetStatsOnNextStart = true
            m.metadata.clearDevice()
            m.timing = Self.drainTiming
            m.pendingNotifications.removeAll { notification in
                if case .deviceReturned = notification { return true }
                return false
            }
            publishStateLocked(token: token, state: .stopped, state: &m)
            m.pendingItems.append(.action(.stop(token: token, unitToStop: unitToStop)))
            return true
        }
    }

    private func claimControlDrainLocked(_ m: inout SharedState) -> Bool {
        guard !m.isTornDown, !m.controlDrainScheduled else { return false }
        m.controlDrainScheduled = true
        return true
    }

    private func dispatchControlDrain() {
        controlQueue.async { [weak self] in
            self?.drainControlQueue()
        }
    }

    // MARK: - Single-Owner Control-Queue Driver (R1 + R2)

    private func drainControlQueue() {
        while true {
            // 1. Drain ALL queued commands and backend events FIRST in strict FIFO order (R2:
            //    an event queued before a publication is processed before that publication).
            let nextItem: ControlItem? = machineLock.withLock { m in
                guard !m.isTornDown, !m.pendingItems.isEmpty else { return nil }
                let item = m.pendingItems.removeFirst()
                if case .backendEvent = item {
                    m.processingBackendEventDepth += 1
                }
                return item
            }

            if let item = nextItem {
                switch item {
                case .action(let action):
                    applyControlActionOnControlQueue(action)
                case .backendEvent(let event):
                    defer {
                        machineLock.withLock { m in
                            m.processingBackendEventDepth = max(0, m.processingBackendEventDepth - 1)
                        }
                    }
                    applyBackendEventOnControlQueue(event)
                }
                continue
            }

            // 2. Drain ONE worker result (after all commands and events queued ahead of it).
            let nextResult: WorkerResult? = machineLock.withLock { m in
                guard !m.isTornDown, !m.pendingWorkerResults.isEmpty else { return nil }
                return m.pendingWorkerResults.removeFirst()
            }

            if let result = nextResult {
                applyWorkerResultOnControlQueue(result)
                continue
            }

            // 3. Run the ONE idempotent level-triggered reconcile function (R2).
            let shouldReRun = reconcileOnControlQueue()
            if shouldReRun {
                continue
            }

            // 4. Exit only if nothing new arrived while reconciling.
            let done: Bool = machineLock.withLock { m in
                if m.isTornDown {
                    m.controlDrainScheduled = false
                    return true
                }
                if !m.pendingItems.isEmpty || !m.pendingWorkerResults.isEmpty {
                    return false
                }
                m.controlDrainScheduled = false
                return true
            }
            if done { return }
        }
    }

    // MARK: - Event & Action Application (invalidate observations only; never decide — R2)

    private func bumpAttemptOnControlQueue() {
        let newID = controller.allocateAttemptID()
        deviceWatch.silenceInFlight(notMatchingAttemptID: newID)
        machineLock.withLock { $0.permittedOpenAttemptID = nil }
    }

    private func applyControlActionOnControlQueue(_ action: ControlAction) {
        switch action {
        case .stop(let token, let unitToStop):
            stopWatchdogOnControlQueue()
            if let item = unitToStop {
                item.resource.dispose()
                if item.emitWillStop {
                    emitStreamEvent(.willStop)
                }
            }

            bumpAttemptOnControlQueue()
            controller.resetForCommandOrRestart(clearSession: true)
            deviceWatch.clearInstalled()

            let stillStopped: Bool = machineLock.withLock { m in
                !m.isTornDown && !m.wanted && m.latestCommandToken == token
            }
            if stillStopped {
                removeSystemListenersOnControlQueue()
            }

            mic_output_rt_reset_gap_anchor(rtStateBox.raw)
            syncDrainTimerOnControlQueue()

        case .start(let token):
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

            guard let resetStats = shouldResetStats else { return }
            stopWatchdogOnControlQueue()

            if resetStats {
                if !isDraining {
                    mic_output_rt_reset_stats(rtStateBox.raw)
                } else {
                    mic_output_rt_reset_gap_anchor(rtStateBox.raw)
                }
            }

            bumpAttemptOnControlQueue()
            controller.resetForCommandOrRestart(clearSession: true)
            syncDrainTimerOnControlQueue()
        }
    }

    private static func hasPendingStartActionLocked(token: UInt64, state m: SharedState) -> Bool {
        m.pendingItems.contains { item in
            if case .action(.start(let startToken)) = item, startToken == token {
                return true
            }
            return false
        }
    }

    /// R2: Events ONLY invalidate observations / advance generation / detach dead running units
    /// and request a reconcile. They NEVER decide or publish `.deviceMissing` or `onDeviceReturned`.
    private func applyBackendEventOnControlQueue(_ event: BackendEvent) {
        switch event {
        case .audioServiceRestarted:
            controller.serviceGeneration &+= 1
            let newGen = controller.serviceGeneration
            deviceWatch.advanceServiceGeneration(newGen)

            enum RestartDetach {
                case detachRunning(ActiveDevice)
                case markStartingMissing
                case observeOnly
                case stopped
            }

            let detach: RestartDetach = machineLock.withLock { m in
                m.serviceGeneration = newGen
                guard !m.isTornDown, m.wanted, let token = m.latestCommandToken else {
                    return .stopped
                }
                m.permittedOpenAttemptID = nil
                m.hasPendingOpen = false
                switch m.phase {
                case .running(let active):
                    mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                    m.phase = .detachingRunningLoss(token: token, willStopPending: true)
                    m.pendingRunningConfirmationToken = (m.lastNotifiedToken == token) ? nil : token
                    m.metadata.clearDevice()
                    m.timing = Self.drainTiming
                    return .detachRunning(active)
                case .starting(let phaseToken):
                    if Self.hasPendingStartActionLocked(token: phaseToken, state: m) {
                        return .observeOnly
                    }
                    m.metadata.clearDevice()
                    m.timing = Self.drainTiming
                    return .markStartingMissing
                case .deviceMissing, .failed, .detachingRunningLoss:
                    return .observeOnly
                case .stopped:
                    return .stopped
                }
            }

            bumpAttemptOnControlQueue()
            controller.resetForCommandOrRestart(clearSession: false)

            switch detach {
            case .stopped:
                return
            case .observeOnly:
                deviceWatch.clearInstalled()
            case .markStartingMissing:
                controller.needsMissingAfterServiceRestart = true
                controller.chosenDeviceID = nil
                controller.isRebuildStarting = false
                deviceWatch.clearInstalled()
            case .detachRunning(let active):
                stopWatchdogOnControlQueue()
                controller.needsMissingAfterServiceRestart = true
                controller.chosenDeviceID = nil
                controller.isRebuildStarting = false
                deviceWatch.clearInstalled()
                active.unitResource.dispose()
                emitStreamEvent(.willStop)
                clearDetachingWillStopPendingOnControlQueue()
                syncDrainTimerOnControlQueue()
            }

        case .deviceIsAliveChanged, .deviceListChanged, .sampleRateChanged, .bufferFrameSizeChanged:
            guard machineLock.withLock({ !$0.isTornDown && $0.wanted }) else { return }
            bumpAttemptOnControlQueue()
            controller.clearProbeObservations()
            if case .deviceIsAliveChanged(let changedID) = event {
                controller.needsAliveCheckDeviceID = changedID
            }
        }
    }

    // MARK: - Worker Result Handling (R1 + R3: stale attempt results are ONLY cleaned up, never adopted)

    private func applyWorkerResultOnControlQueue(_ result: WorkerResult) {
        switch result {
        case .found(
            let attemptID,
            let token,
            let serviceGeneration,
            let eventGeneration,
            let descriptor,
            let completion
        ):
            defer { completion.fire() }
            if controller.inFlightFind?.attemptID == attemptID {
                controller.inFlightFind = nil
            }
            let currentMeta: (wanted: Bool, latestToken: UInt64?, eventGen: UInt64) = machineLock.withLock { m in
                (m.wanted && !m.isTornDown, m.latestCommandToken, m.eventGeneration)
            }
            guard currentMeta.wanted,
                  attemptID == controller.currentAttemptID,
                  serviceGeneration == controller.serviceGeneration,
                  eventGeneration == currentMeta.eventGen,
                  currentMeta.latestToken == token else {
                // R3: stale result discarded, never adopted.
                return
            }
            controller.confirmedDiscovery = ConfirmedDiscovery(
                serviceGeneration: serviceGeneration,
                eventGeneration: eventGeneration,
                descriptor: descriptor
            )

        case .watchInstalled(
            let attemptID,
            let token,
            let serviceGeneration,
            let deviceID,
            let eventGeneration,
            let installResult,
            let completion
        ):
            defer { completion.fire() }
            let target = WatchTarget(deviceID: deviceID, serviceGeneration: serviceGeneration)
            let currentMeta: (wanted: Bool, latestToken: UInt64?, eventGen: UInt64) = machineLock.withLock { m in
                (m.wanted && !m.isTornDown, m.latestCommandToken, m.eventGeneration)
            }
            let isCurrent = currentMeta.wanted
                && attemptID == controller.currentAttemptID
                && serviceGeneration == controller.serviceGeneration
                && eventGeneration == currentMeta.eventGen
                && currentMeta.latestToken == token

            switch installResult {
            case .success(let resource):
                let adopted = deviceWatch.finishInstall(
                    attemptID: attemptID,
                    target: target,
                    resource: resource,
                    adopt: isCurrent
                )
                if adopted {
                    // Always require a fresh post-install liveness read on the newly installed registration.
                    controller.confirmedLiveness = nil
                    controller.inFlightAliveRead = nil
                }
            case .failure(let error):
                deviceWatch.finishInstall(
                    attemptID: attemptID,
                    target: target,
                    resource: nil,
                    adopt: false
                )
                guard isCurrent else { return }
                controller.pendingFailureCheck = PendingFailureCheck(
                    deviceID: deviceID,
                    reason: String(describing: error),
                    alwaysFail: false
                )
                controller.confirmedDiscovery = nil
                controller.confirmedLiveness = nil
            }

        case .livenessRead(
            let attemptID,
            let token,
            let serviceGeneration,
            let deviceID,
            let registrationID,
            let eventGeneration,
            let alive,
            let completion
        ):
            defer { completion.fire() }
            if controller.inFlightAliveRead?.attemptID == attemptID {
                controller.inFlightAliveRead = nil
            }
            let currentMeta: (wanted: Bool, latestToken: UInt64?, eventGen: UInt64) = machineLock.withLock { m in
                (m.wanted && !m.isTornDown, m.latestCommandToken, m.eventGeneration)
            }
            guard currentMeta.wanted,
                  attemptID == controller.currentAttemptID,
                  serviceGeneration == controller.serviceGeneration,
                  eventGeneration == currentMeta.eventGen,
                  currentMeta.latestToken == token,
                  deviceWatch.watchedRegistrationID == registrationID,
                  deviceWatch.watchedDeviceID == deviceID else {
                // R3: stale result discarded, never adopted.
                return
            }
            controller.confirmedLiveness = ConfirmedLiveness(
                serviceGeneration: serviceGeneration,
                eventGeneration: eventGeneration,
                registrationID: registrationID,
                deviceID: deviceID,
                alive: alive
            )

        case .openFinished(
            let attemptID,
            let token,
            let serviceGeneration,
            let deviceID,
            let eventGeneration,
            let isRebuild,
            let outcome,
            let completion
        ):
            if controller.inFlightOpen?.attemptID == attemptID {
                controller.inFlightOpen = nil
            }

            let isCurrent: Bool = machineLock.withLock { m in
                if m.permittedOpenAttemptID == attemptID {
                    m.permittedOpenAttemptID = nil
                }
                guard !m.isTornDown,
                      m.wanted,
                      m.latestCommandToken == token,
                      m.eventGeneration == eventGeneration,
                      m.pendingItems.isEmpty,
                      attemptID == controller.currentAttemptID,
                      serviceGeneration == controller.serviceGeneration,
                      case .starting(let phaseToken) = m.phase,
                      phaseToken == token else {
                    return false
                }
                return true
            }

            if !isCurrent {
                // R3: Stale open worker result is ONLY cleaned up, NEVER adopted!
                outcome.cleanupResources()
                releaseOpenWorkerSlotLocked(attemptID: attemptID)
                completion.fire()
                syncDrainTimerOnControlQueue()
                return
            }

            switch outcome {
            case .cancelled:
                releaseOpenWorkerSlotLocked(attemptID: attemptID)
                completion.fire()
                controller.confirmedDiscovery = nil
                controller.confirmedLiveness = nil
                syncDrainTimerOnControlQueue()

            case .needsRebuild:
                releaseOpenWorkerSlotLocked(attemptID: attemptID)
                completion.fire()
                bumpAttemptOnControlQueue()
                controller.confirmedDiscovery = nil
                controller.confirmedLiveness = nil
                syncDrainTimerOnControlQueue()

            case .postStartDeviceLost(let liveDescriptor):
                releaseOpenWorkerSlotLocked(attemptID: attemptID)
                completion.fire()
                if liveDescriptor?.deviceID != deviceID || liveDescriptor?.isAlive != false {
                    deviceWatch.clearInstalled()
                }
                controller.confirmedLiveness = nil
                controller.postStartLostDeviceID = deviceID
                controller.confirmedDiscovery = ConfirmedDiscovery(
                    serviceGeneration: serviceGeneration,
                    eventGeneration: eventGeneration,
                    descriptor: liveDescriptor
                )
                syncDrainTimerOnControlQueue()

            case .unboundFailure(let reason):
                releaseOpenWorkerSlotLocked(attemptID: attemptID)
                completion.fire()
                deviceWatch.clearInstalled()
                controller.confirmedLiveness = nil
                controller.pendingFailureCheck = PendingFailureCheck(
                    deviceID: deviceID,
                    reason: reason,
                    alwaysFail: true
                )
                syncDrainTimerOnControlQueue()

            case .backendError(let error):
                releaseOpenWorkerSlotLocked(attemptID: attemptID)
                completion.fire()
                controller.pendingFailureCheck = PendingFailureCheck(
                    deviceID: deviceID,
                    reason: String(describing: error),
                    alwaysFail: false
                )
                controller.confirmedDiscovery = nil
                controller.confirmedLiveness = nil
                syncDrainTimerOnControlQueue()

            case .readyToCommit(let unitResource, let descriptor):
                commitOpenedUnitOnControlQueue(
                    attemptID: attemptID,
                    token: token,
                    serviceGeneration: serviceGeneration,
                    expectedEventGeneration: eventGeneration,
                    isRebuild: isRebuild,
                    unitResource: unitResource,
                    descriptor: descriptor,
                    completion: completion
                )
            }
        }
    }

    private func releaseOpenWorkerSlotLocked(attemptID: UInt64) {
        machineLock.withLock { m in
            if m.runningOpenWorkerAttemptID == attemptID {
                m.runningOpenWorkerAttemptID = nil
            }
            if m.permittedOpenAttemptID == attemptID {
                m.permittedOpenAttemptID = nil
            }
        }
    }

    // MARK: - The ONE Idempotent Level-Triggered Reconcile Function (R2 + R3 + R4)

    /// Decides the next step solely from `(wanted, phase, serviceGeneration, eventGeneration,
    /// latest confirmed observations, installed/in-flight resources)`.
    /// Returns `true` if state transitioned synchronously and `reconcileOnControlQueue` should
    /// run again after draining any newly queued items.
    private func reconcileOnControlQueue() -> Bool {
        struct Snapshot {
            let isTornDown: Bool
            let hasPendingItems: Bool
            let hasPendingWorkerResults: Bool
            let wanted: Bool
            let latestToken: UInt64?
            let phase: Phase
            let eventGeneration: UInt64
            let pendingRunningConfirmationToken: UInt64?
        }

        let snap: Snapshot = machineLock.withLock { m in
            Snapshot(
                isTornDown: m.isTornDown,
                hasPendingItems: !m.pendingItems.isEmpty,
                hasPendingWorkerResults: !m.pendingWorkerResults.isEmpty,
                wanted: m.wanted,
                latestToken: m.latestCommandToken,
                phase: m.phase,
                eventGeneration: m.eventGeneration,
                pendingRunningConfirmationToken: m.pendingRunningConfirmationToken
            )
        }

        if snap.isTornDown {
            stopPreferredRecheckTimerOnControlQueue()
            return false
        }
        defer {
            syncPreferredRecheckTimerOnControlQueue()
        }
        // R2: Process any queued event/command/result before deciding or publishing.
        if snap.hasPendingItems || snap.hasPendingWorkerResults {
            return true
        }

        // 1. Not wanted (`.stopped`): ensure all watches, listeners, and drain timer are settled.
        guard snap.wanted, let currentToken = snap.latestToken else {
            machineLock.withLock { $0.hasPendingOpen = false }
            deviceWatch.clearInstalled()
            removeSystemListenersOnControlQueue()
            syncDrainTimerOnControlQueue()
            return false
        }

        let serviceGen = controller.serviceGeneration
        let eventGen = snap.eventGeneration

        // 2. Ensure system HAL listeners are installed for the current service generation.
        if systemListenersInstalledGeneration != serviceGen {
            do {
                try ensureSystemListenersOnControlQueue(for: serviceGen)
            } catch {
                controller.needsMissingAfterServiceRestart = false
                controller.chosenDeviceID = nil
                controller.isRebuildStarting = false
                deviceWatch.clearInstalled()
                let isDetachingLoss: Bool
                if case .detachingRunningLoss = snap.phase { isDetachingLoss = true } else { isDetachingLoss = false }
                let published = publishTerminalFailureOrMissingLocked(
                    expectedToken: currentToken,
                    expectedServiceGen: serviceGen,
                    expectedEventGen: eventGen,
                    newState: .failed(String(describing: error)),
                    allowTokenUpdateFromDetaching: isDetachingLoss
                )
                syncDrainTimerOnControlQueue()
                return !published
            }
        }

        // 3. Complete any detached running-loss or post-service-restart `.deviceMissing` publication (R4).
        let shouldPublishRestartOrDetachedMissing: Bool = {
            switch snap.phase {
            case .detachingRunningLoss(_, let willStopPending):
                return !willStopPending
            case .starting:
                return controller.needsMissingAfterServiceRestart
            case .stopped, .running, .deviceMissing, .failed:
                return false
            }
        }()

        if shouldPublishRestartOrDetachedMissing {
            let isDetachingLoss: Bool
            if case .detachingRunningLoss = snap.phase { isDetachingLoss = true } else { isDetachingLoss = false }
            let wdFail = isDetachingLoss ? controller.detachedWatchdogFailure : nil
            let newState: OutputState = wdFail.map { .failed($0.reason) } ?? .deviceMissing
            let published = publishTerminalFailureOrMissingLocked(
                expectedToken: currentToken,
                expectedServiceGen: serviceGen,
                expectedEventGen: eventGen,
                newState: newState,
                allowTokenUpdateFromDetaching: isDetachingLoss
            )
            if published {
                controller.needsMissingAfterServiceRestart = false
                controller.detachedWatchdogFailure = nil
                controller.clearSessionTracking()
                controller.postStartLostDeviceID = nil
                controller.pendingFailureCheck = nil
                if let wdFail {
                    controller.failedDescriptor = FailedDescriptorRecord(
                        serviceGeneration: serviceGen,
                        deviceID: wdFail.deviceID,
                        failedWhileUsable: true
                    )
                    syncDrainTimerOnControlQueue()
                    return false
                }
                syncDrainTimerOnControlQueue()
            }
            // Re-run immediately so `.deviceMissing` can discover/watch any live replacement.
            return true
        }

        // 4. Phase-specific level-triggered reconciliation.
        switch snap.phase {
        case .stopped, .detachingRunningLoss:
            return false

        case .running(let active):
            return reconcileRunningOnControlQueue(
                active: active,
                currentToken: currentToken,
                serviceGen: serviceGen,
                eventGen: eventGen,
                pendingConfirmToken: snap.pendingRunningConfirmationToken
            )

        case .starting(let phaseToken):
            guard phaseToken == currentToken else { return true }
            return reconcileStartingOnControlQueue(
                token: phaseToken,
                serviceGen: serviceGen,
                eventGen: eventGen
            )

        case .deviceMissing(let phaseToken):
            guard phaseToken == currentToken else { return true }
            return reconcileUnavailableOnControlQueue(
                token: phaseToken,
                serviceGen: serviceGen,
                eventGen: eventGen
            )

        case .failed(let phaseToken, _):
            guard phaseToken == currentToken else { return true }
            return reconcileUnavailableOnControlQueue(
                token: phaseToken,
                serviceGen: serviceGen,
                eventGen: eventGen
            )
        }
    }

    private func reconcileRunningOnControlQueue(
        active: ActiveDevice,
        currentToken: UInt64,
        serviceGen: UInt64,
        eventGen: UInt64,
        pendingConfirmToken: UInt64?
    ) -> Bool {
        machineLock.withLock { $0.hasPendingOpen = false }

        // Require a confirmed discovery under the current `(serviceGen, eventGen)`.
        guard let discovery = controller.confirmedDiscovery,
              discovery.serviceGeneration == serviceGen,
              discovery.eventGeneration == eventGen else {
            ensureFindInFlightOnControlQueue(
                token: currentToken,
                serviceGen: serviceGen,
                eventGen: eventGen
            )
            return false
        }

        // If a `deviceIsAliveChanged` targeted the active device, also confirm its liveness read.
        if controller.needsAliveCheckDeviceID == active.descriptor.deviceID,
           let regID = deviceWatch.watchedRegistrationID,
           deviceWatch.watchedDeviceID == active.descriptor.deviceID {
            let target = WatchTarget(deviceID: active.descriptor.deviceID, serviceGeneration: serviceGen)
            guard let liveness = controller.confirmedLiveness,
                  liveness.serviceGeneration == serviceGen,
                  liveness.eventGeneration == eventGen,
                  liveness.registrationID == regID,
                  liveness.deviceID == active.descriptor.deviceID else {
                ensureAliveReadInFlightOnControlQueue(
                    token: currentToken,
                    target: target,
                    registrationID: regID,
                    eventGen: eventGen
                )
                return false
            }
            if !liveness.alive {
                controller.confirmedDiscovery = nil
                detachRunningUnitForLossOnControlQueue(
                    active: active,
                    expectedEventGen: eventGen,
                    retainWatch: true
                )
                return true
            }
        }

        // Evaluate confirmed discovery against the running unit.
        guard let desc = discovery.descriptor, Self.isValidCapabilities(desc) else {
            let retainDeadWatch = (discovery.descriptor?.deviceID == active.descriptor.deviceID
                && discovery.descriptor?.isAlive == false)
            detachRunningUnitForLossOnControlQueue(
                active: active,
                expectedEventGen: eventGen,
                retainWatch: retainDeadWatch
            )
            return true
        }

        if desc.deviceID != active.descriptor.deviceID
            || desc.uid != active.descriptor.uid
            || desc.sampleRate != active.descriptor.sampleRate
            || desc.bufferFrameSize != active.descriptor.bufferFrameSize {
            // Live rebuild required: invoke deterministic pre-rebuild hook, then atomically verify
            // no newer event arrived before detaching `.running` into `.starting`.
            let beforeHook = machineLock.withLock { $0.testingBeforeBeginRebuildHook }
            beforeHook?()

            enum RebuildDetach {
                case detached(token: UInt64)
                case retry
                case ignore
            }

            let detachDecision: RebuildDetach = machineLock.withLock { m in
                guard !m.isTornDown, m.wanted, let latestToken = m.latestCommandToken else {
                    return .ignore
                }
                guard case .running(let cur) = m.phase, cur.attemptID == active.attemptID else {
                    return .ignore
                }
                guard m.eventGeneration == eventGen, m.pendingItems.isEmpty else {
                    return .retry
                }
                mic_output_rt_set_render_enabled(rtStateBox.raw, false)
                m.phase = .starting(token: latestToken)
                m.pendingRunningConfirmationToken = nil
                m.metadata.clearDevice()
                m.timing = Self.drainTiming
                publishStateLocked(token: latestToken, state: .starting, state: &m)
                return .detached(token: latestToken)
            }

            switch detachDecision {
            case .ignore:
                return false
            case .retry:
                return true
            case .detached:
                stopWatchdogOnControlQueue()
                active.unitResource.dispose()
                if desc.deviceID != active.descriptor.deviceID {
                    deviceWatch.clearInstalled()
                    controller.confirmedLiveness = nil
                }
                emitStreamEvent(.willStop)
                syncDrainTimerOnControlQueue()

                bumpAttemptOnControlQueue()
                controller.isRebuildStarting = true
                controller.chosenDeviceID = desc.deviceID
                controller.needsAliveCheckDeviceID = nil
                // Preserve confirmedDiscovery for the same (serviceGen, eventGen) so rebuild
                // proceeds directly to watch/open unless a newer event arrived during `.willStop`.
                return true
            }
        }

        // Device survived unchanged: clear alive-check flag and confirm any deferred running token.
        controller.needsAliveCheckDeviceID = nil
        let confirmedOrClean: Bool = machineLock.withLock { m in
            guard !m.isTornDown, m.wanted else { return true }
            guard m.eventGeneration == eventGen, m.pendingItems.isEmpty else {
                return false
            }
            if case .running(var cur) = m.phase, cur.attemptID == active.attemptID {
                cur.eventGeneration = eventGen
                m.phase = .running(cur)
                if let confirmToken = m.pendingRunningConfirmationToken,
                   m.latestCommandToken == confirmToken,
                   cur.token == confirmToken {
                    m.pendingRunningConfirmationToken = nil
                    publishStateLocked(token: confirmToken, state: .running, state: &m)
                }
            } else if pendingConfirmToken != nil {
                return false
            }
            return true
        }
        return !confirmedOrClean
    }

    @discardableResult
    private func detachRunningUnitForLossOnControlQueue(
        active: ActiveDevice,
        expectedEventGen: UInt64,
        retainWatch: Bool,
        watchdogFailureReason: String? = nil,
        watchdogExpectedCallbackCount: UInt64? = nil
    ) -> Bool {
        enum DetachDecision {
            case detached
            case skipped
            case watchdogProgressResumed(UInt64)
        }

        let decision: DetachDecision = machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  let currentToken = m.latestCommandToken,
                  case .running(let cur) = m.phase,
                  cur.attemptID == active.attemptID else {
                return .skipped
            }
            guard m.eventGeneration == expectedEventGen, m.pendingItems.isEmpty else {
                return .skipped
            }
            if let expectedCount = watchdogExpectedCallbackCount {
                let latestCount = readWatchdogCallbackCount()
                if latestCount != expectedCount {
                    return .watchdogProgressResumed(latestCount)
                }
            }
            mic_output_rt_set_render_enabled(rtStateBox.raw, false)
            m.phase = .detachingRunningLoss(token: currentToken, willStopPending: true)
            m.pendingRunningConfirmationToken = (m.lastNotifiedToken == currentToken) ? nil : currentToken
            m.metadata.clearDevice()
            m.timing = Self.drainTiming
            return .detached
        }
        switch decision {
        case .skipped:
            return false
        case .watchdogProgressResumed(let latestCount):
            watchdogLastCallbackCount = latestCount
            watchdogLastProgressNs = watchdogNowNs()
            return false
        case .detached:
            break
        }

        stopWatchdogOnControlQueue()
        controller.needsAliveCheckDeviceID = nil
        if let watchdogFailureReason {
            controller.detachedWatchdogFailure = (active.descriptor.deviceID, watchdogFailureReason)
        }
        active.unitResource.dispose()
        if !retainWatch {
            deviceWatch.clearInstalled()
            controller.confirmedLiveness = nil
        }
        emitStreamEvent(.willStop)
        clearDetachingWillStopPendingOnControlQueue()
        syncDrainTimerOnControlQueue()
        return true
    }

    private func reconcileStartingOnControlQueue(
        token: UInt64,
        serviceGen: UInt64,
        eventGen: UInt64
    ) -> Bool {
        syncDrainTimerOnControlQueue()

        // Step A: If post-start revalidation already proved `postStartLostDeviceID` died/changed,
        // publish `.deviceMissing` from reconcile now (R4) and continue into `.deviceMissing`.
        if controller.postStartLostDeviceID != nil {
            machineLock.withLock { $0.hasPendingOpen = false }
            let published = publishTerminalFailureOrMissingLocked(
                expectedToken: token,
                expectedServiceGen: serviceGen,
                expectedEventGen: eventGen,
                newState: .deviceMissing,
                allowTokenUpdateFromDetaching: false
            )
            if published {
                controller.postStartLostDeviceID = nil
                controller.clearSessionTracking()
            }
            return true
        }

        // Step B: Require a confirmed discovery under the current `(serviceGen, eventGen)`.
        guard let discovery = controller.confirmedDiscovery,
              discovery.serviceGeneration == serviceGen,
              discovery.eventGeneration == eventGen else {
            ensureFindInFlightOnControlQueue(
                token: token,
                serviceGen: serviceGen,
                eventGen: eventGen
            )
            return false
        }

        // Step C: Resolve any pending backend failure (listener install, binding mismatch, or open/start error).
        if let pendingFailure = controller.pendingFailureCheck {
            machineLock.withLock { $0.hasPendingOpen = false }
            let stillSameAliveDevice: Bool = {
                if pendingFailure.alwaysFail { return true }
                guard let desc = discovery.descriptor else { return false }
                return desc.isAlive && desc.deviceID == pendingFailure.deviceID
            }()
            if stillSameAliveDevice {
                deviceWatch.clearInstalled()
                controller.confirmedLiveness = nil
                let published = publishTerminalFailureOrMissingLocked(
                    expectedToken: token,
                    expectedServiceGen: serviceGen,
                    expectedEventGen: eventGen,
                    newState: .failed(pendingFailure.reason),
                    allowTokenUpdateFromDetaching: false
                )
                if published {
                    controller.pendingFailureCheck = nil
                    controller.clearSessionTracking()
                    let usableAtFailure = discovery.descriptor.map { Self.isValidCapabilities($0) } ?? false
                    controller.failedDescriptor = FailedDescriptorRecord(
                        serviceGeneration: serviceGen,
                        deviceID: pendingFailure.deviceID,
                        failedWhileUsable: usableAtFailure
                    )
                    return false
                }
                return true
            } else {
                let retainDeadWatch = (discovery.descriptor?.deviceID == pendingFailure.deviceID
                    && discovery.descriptor?.isAlive == false
                    && deviceWatch.currentTarget == WatchTarget(deviceID: pendingFailure.deviceID, serviceGeneration: serviceGen))
                if !retainDeadWatch {
                    deviceWatch.clearInstalled()
                    controller.confirmedLiveness = nil
                }
                let published = publishTerminalFailureOrMissingLocked(
                    expectedToken: token,
                    expectedServiceGen: serviceGen,
                    expectedEventGen: eventGen,
                    newState: .deviceMissing,
                    allowTokenUpdateFromDetaching: false
                )
                if published {
                    controller.pendingFailureCheck = nil
                    controller.clearSessionTracking()
                }
                return true
            }
        }

        // Step D: Evaluate discovery for absence, death, or replacement of an already-chosen device.
        guard let desc = discovery.descriptor, desc.isAlive else {
            machineLock.withLock { $0.hasPendingOpen = false }
            let deadTarget = discovery.descriptor.map { WatchTarget(deviceID: $0.deviceID, serviceGeneration: serviceGen) }
            if deadTarget == nil || deviceWatch.currentTarget != deadTarget {
                deviceWatch.clearInstalled()
                controller.confirmedLiveness = nil
            }
            let published = publishTerminalFailureOrMissingLocked(
                expectedToken: token,
                expectedServiceGen: serviceGen,
                expectedEventGen: eventGen,
                newState: .deviceMissing,
                allowTokenUpdateFromDetaching: false
            )
            if published {
                controller.clearSessionTracking()
            }
            return !published || (deadTarget != nil)
        }

        if let chosen = controller.chosenDeviceID, desc.deviceID != chosen {
            // The device chosen for this starting episode was replaced by a different deviceID:
            // publish `.deviceMissing` (R4) and re-run reconcile so `.deviceMissing` watches and
            // reports the replacement via `onDeviceReturned`.
            machineLock.withLock { $0.hasPendingOpen = false }
            deviceWatch.clearInstalled()
            controller.confirmedLiveness = nil
            let published = publishTerminalFailureOrMissingLocked(
                expectedToken: token,
                expectedServiceGen: serviceGen,
                expectedEventGen: eventGen,
                newState: .deviceMissing,
                allowTokenUpdateFromDetaching: false
            )
            if published {
                controller.clearSessionTracking()
            }
            return true
        }

        controller.chosenDeviceID = desc.deviceID
        let target = WatchTarget(deviceID: desc.deviceID, serviceGeneration: serviceGen)

        // Step E: Ensure `target` is watched (R3: at most one install per target in flight).
        if deviceWatch.currentTarget != target {
            if deviceWatch.installed != nil {
                deviceWatch.clearInstalled()
                controller.confirmedLiveness = nil
                controller.inFlightAliveRead = nil
            }
            if deviceWatch.hasInFlightInstall(for: target) {
                // R3: Defer until the in-flight install for this exact target finishes/cleans up.
                machineLock.withLock { $0.testingOnDeferredWatchInstallCollision }?(target.deviceID, target.serviceGeneration)
                return false
            }
            launchWatchInstallOnProbeQueue(
                token: token,
                target: target,
                eventGen: eventGen
            )
            return false
        }

        // Step F: Require confirmed post-install liveness read on the installed registration.
        guard let regID = deviceWatch.watchedRegistrationID else { return true }
        let livenessMatches = controller.confirmedLiveness.map { liv in
            liv.serviceGeneration == serviceGen
                && liv.eventGeneration == eventGen
                && liv.registrationID == regID
                && liv.deviceID == desc.deviceID
        } ?? false

        if !livenessMatches {
            ensureAliveReadInFlightOnControlQueue(
                token: token,
                target: target,
                registrationID: regID,
                eventGen: eventGen
            )
            return false
        }

        if controller.confirmedLiveness?.alive == false {
            machineLock.withLock { $0.hasPendingOpen = false }
            controller.needsAliveCheckDeviceID = nil
            let published = publishTerminalFailureOrMissingLocked(
                expectedToken: token,
                expectedServiceGen: serviceGen,
                expectedEventGen: eventGen,
                newState: .deviceMissing,
                allowTokenUpdateFromDetaching: false
            )
            if published {
                controller.clearSessionTracking()
                // Re-discover once in `.deviceMissing`: absent clears the watch, dead retains it, replacement moves it.
                controller.confirmedDiscovery = nil
            }
            return true
        }

        controller.needsAliveCheckDeviceID = nil

        // Step G: Open & start the unit serially on `openQueue` (max 1 open worker at a time).
        if let openInFlight = controller.inFlightOpen {
            if openInFlight.attemptID == controller.currentAttemptID
                && openInFlight.token == token
                && openInFlight.serviceGeneration == serviceGen
                && openInFlight.eventGeneration == eventGen
                && openInFlight.descriptor.deviceID == desc.deviceID
                && openInFlight.descriptor.uid == desc.uid
                && openInFlight.descriptor.sampleRate == desc.sampleRate
                && openInFlight.descriptor.bufferFrameSize == desc.bufferFrameSize {
                // Current open attempt for this exact descriptor is already running.
                return false
            }
            // Stale open worker still occupies `openQueue`; wait for it to exit while `deviceWatch`
            // continuously monitors `target`.
            machineLock.withLock { m in
                m.permittedOpenAttemptID = nil
                m.hasPendingOpen = true
            }
            return false
        }

        launchOpenWorkerOnOpenQueue(
            attemptID: controller.currentAttemptID,
            token: token,
            serviceGen: serviceGen,
            eventGen: eventGen,
            descriptor: desc,
            isRebuild: controller.isRebuildStarting
        )
        return false
    }

    private func reconcileUnavailableOnControlQueue(
        token: UInt64,
        serviceGen: UInt64,
        eventGen: UInt64
    ) -> Bool {
        machineLock.withLock { $0.hasPendingOpen = false }
        syncDrainTimerOnControlQueue()

        // Step A: Require a confirmed discovery under the current `(serviceGen, eventGen)`.
        guard let discovery = controller.confirmedDiscovery,
              discovery.serviceGeneration == serviceGen,
              discovery.eventGeneration == eventGen else {
            ensureFindInFlightOnControlQueue(
                token: token,
                serviceGen: serviceGen,
                eventGen: eventGen
            )
            return false
        }

        // Step B: If a watch-install error occurred while watching a returning candidate,
        // inspect the refreshed discovery to decide whether the device died or failed permanently.
        if let pendingFailure = controller.pendingFailureCheck {
            controller.pendingFailureCheck = nil
            if let desc = discovery.descriptor, desc.deviceID == pendingFailure.deviceID {
                if desc.isAlive {
                    deviceWatch.clearInstalled()
                    controller.confirmedLiveness = nil
                    let published = publishTerminalFailureOrMissingLocked(
                        expectedToken: token,
                        expectedServiceGen: serviceGen,
                        expectedEventGen: eventGen,
                        newState: .failed(pendingFailure.reason),
                        allowTokenUpdateFromDetaching: false
                    )
                    if published {
                        controller.failedDescriptor = FailedDescriptorRecord(
                            serviceGeneration: serviceGen,
                            deviceID: desc.deviceID,
                            failedWhileUsable: Self.isValidCapabilities(desc)
                        )
                        return false
                    }
                    return true
                }
                controller.lastDeadLivenessCheck = DeadLivenessRecord(
                    serviceGeneration: serviceGen,
                    eventGeneration: eventGen,
                    deviceID: desc.deviceID
                )
            }
        }

        // Step C: Distinguish absence / invalid-live capabilities (clear watch) from enumerated dead matching device (keep/install liveness watch).
        guard let desc = discovery.descriptor, !desc.isAlive || Self.isValidCapabilities(desc) else {
            controller.reportedReturn = nil
            controller.failedDescriptor = nil
            controller.needsAliveCheckDeviceID = nil
            deviceWatch.clearInstalled()
            controller.confirmedLiveness = nil
            return false
        }

        if desc.isAlive {
            if let failed = controller.failedDescriptor,
               failed.serviceGeneration == serviceGen,
               failed.deviceID == desc.deviceID {
                if failed.failedWhileUsable {
                    deviceWatch.clearInstalled()
                    controller.confirmedLiveness = nil
                    return false
                }
                // Device previously failed only because its capabilities were unreadable/invalid;
                // now it is usable (`Self.isValidCapabilities(desc)`), so allow recovery.
                controller.failedDescriptor = nil
            }
        } else {
            controller.reportedReturn = nil
            controller.failedDescriptor = nil
            controller.needsAliveCheckDeviceID = nil
        }

        let target = WatchTarget(deviceID: desc.deviceID, serviceGeneration: serviceGen)

        // Bounded guard against pathological find=alive/isDeviceAlive=false or dead-device watch-install errors
        // within the same `(serviceGen, eventGen, deviceID)`.
        if let deadCheck = controller.lastDeadLivenessCheck,
           deadCheck.serviceGeneration == serviceGen,
           deadCheck.eventGeneration == eventGen,
           deadCheck.deviceID == desc.deviceID,
           desc.isAlive || deviceWatch.currentTarget != target {
            if deviceWatch.currentTarget != target {
                deviceWatch.clearInstalled()
                controller.confirmedLiveness = nil
            }
            return false
        }

        // Step D: Ensure `target` is watched (live candidate OR enumerated dead device awaiting alive-only return).
        if deviceWatch.currentTarget != target {
            if deviceWatch.installed != nil {
                deviceWatch.clearInstalled()
                controller.confirmedLiveness = nil
                controller.inFlightAliveRead = nil
            }
            if deviceWatch.hasInFlightInstall(for: target) {
                machineLock.withLock { $0.testingOnDeferredWatchInstallCollision }?(target.deviceID, target.serviceGeneration)
                return false
            }
            launchWatchInstallOnProbeQueue(
                token: token,
                target: target,
                eventGen: eventGen
            )
            return false
        }

        // Step E: Require a confirmed post-install liveness read under the current `(serviceGen, eventGen)`.
        guard let regID = deviceWatch.watchedRegistrationID else { return true }
        guard let liveness = controller.confirmedLiveness,
              liveness.serviceGeneration == serviceGen,
              liveness.eventGeneration == eventGen,
              liveness.registrationID == regID,
              liveness.deviceID == desc.deviceID else {
            ensureAliveReadInFlightOnControlQueue(
                token: token,
                target: target,
                registrationID: regID,
                eventGen: eventGen
            )
            return false
        }

        if !liveness.alive {
            // Enumerated dead device stays watched without opening or reporting.
            // If `findDevice` had seen it alive, re-discover once so disappearance clears the watch or replacement moves it.
            controller.reportedReturn = nil
            controller.needsAliveCheckDeviceID = nil
            guard desc.isAlive else { return false }
            controller.lastDeadLivenessCheck = DeadLivenessRecord(
                serviceGeneration: serviceGen,
                eventGeneration: eventGen,
                deviceID: desc.deviceID
            )
            controller.confirmedDiscovery = nil
            return true
        }

        guard desc.isAlive else {
            // Device woke up before/during dead-device watch install: re-discover live capabilities before reporting.
            controller.confirmedDiscovery = nil
            return true
        }

        controller.needsAliveCheckDeviceID = nil

        // Step F: Publish `onDeviceReturned` ONLY from reconcile, ONLY from an observation
        // confirmed under the current service generation with no queued events ahead of it, and
        // record `reportedReturn` strictly AFTER publication succeeds (R2 + R4).
        if let reported = controller.reportedReturn,
           reported.serviceGeneration == serviceGen,
           reported.descriptor.deviceID == desc.deviceID {
            return false
        }

        let published: Bool = machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  m.latestCommandToken == token,
                  m.pendingItems.isEmpty,
                  m.eventGeneration == eventGen,
                  m.serviceGeneration == serviceGen else {
                return false
            }
            switch m.phase {
            case .deviceMissing(let t), .failed(let t, _):
                guard t == token else { return false }
                enqueueDeviceReturnedLocked(token: token, serviceGeneration: serviceGen, state: &m)
                return true
            case .stopped, .starting, .running, .detachingRunningLoss:
                return false
            }
        }

        if published {
            controller.reportedReturn = ReportedReturn(serviceGeneration: serviceGen, descriptor: desc)
            return false
        }
        // A newer event or command arrived before publication; drain and reconcile fresh (R2).
        return true
    }

    private func publishTerminalFailureOrMissingLocked(
        expectedToken: UInt64,
        expectedServiceGen: UInt64,
        expectedEventGen: UInt64,
        newState: OutputState,
        allowTokenUpdateFromDetaching: Bool
    ) -> Bool {
        machineLock.withLock { $0.testingBeforeTerminalPublishLockHook }?()

        return machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  let latest = m.latestCommandToken,
                  m.pendingItems.isEmpty,
                  m.eventGeneration == expectedEventGen,
                  m.serviceGeneration == expectedServiceGen else {
                return false
            }
            let publishToken: UInt64
            if allowTokenUpdateFromDetaching {
                guard case .detachingRunningLoss(let detachToken, let willStopPending) = m.phase,
                      !willStopPending,
                      detachToken == latest else {
                    return false
                }
                publishToken = detachToken
            } else {
                guard latest == expectedToken else {
                    return false
                }
                publishToken = expectedToken
            }

            m.pendingRunningConfirmationToken = nil
            m.permittedOpenAttemptID = nil
            m.hasPendingOpen = false
            m.metadata.clearDevice()
            m.timing = Self.drainTiming

            switch newState {
            case .deviceMissing:
                m.phase = .deviceMissing(token: publishToken)
            case .failed(let reason):
                m.phase = .failed(token: publishToken, reason: reason)
            default:
                return false
            }

            publishStateLocked(token: publishToken, state: newState, state: &m)
            return true
        }
    }

    private func clearDetachingWillStopPendingOnControlQueue() {
        machineLock.withLock { m in
            if case .detachingRunningLoss(let t, true) = m.phase {
                m.phase = .detachingRunningLoss(token: t, willStopPending: false)
            }
        }
    }

    // MARK: - Pure Workers (R1: return results carrying attempt/token/gen/deviceID; change nothing)

    private func makeProbeCompletionSignalOnControlQueue() -> OnceSignal {
        let (onBegin, onEnd): ((@Sendable () -> Void)?, (@Sendable () -> Void)?) = machineLock.withLock { m in
            m.inFlightProbeTaskCount += 1
            return (m.testingOnProbeTaskBegin, m.testingOnProbeTaskEnd)
        }
        onBegin?()
        return OnceSignal { [weak self] in
            if let self {
                self.machineLock.withLock { m in
                    m.inFlightProbeTaskCount = max(0, m.inFlightProbeTaskCount - 1)
                }
            }
            onEnd?()
        }
    }

    private func enqueueWorkerResult(_ result: WorkerResult) {
        let accepted: Bool = machineLock.withLock { m in
            guard !m.isTornDown else { return false }
            m.pendingWorkerResults.append(result)
            let dispatch = claimControlDrainLocked(&m)
            if dispatch {
                dispatchControlDrain()
            }
            return true
        }
        if !accepted {
            result.cleanupAndComplete()
        }
    }

    private func ensureFindInFlightOnControlQueue(
        token: UInt64,
        serviceGen: UInt64,
        eventGen: UInt64
    ) {
        let attemptID = controller.currentAttemptID
        if let existing = controller.inFlightFind,
           existing.attemptID == attemptID,
           existing.token == token,
           existing.serviceGeneration == serviceGen,
           existing.eventGeneration == eventGen {
            return
        }

        controller.inFlightFind = InFlightFind(
            attemptID: attemptID,
            token: token,
            serviceGeneration: serviceGen,
            eventGeneration: eventGen
        )

        let backend = self.backend
        let preferredUIDs = self.preferredDeviceUIDs
        let completion = makeProbeCompletionSignalOnControlQueue()

        probeQueue.async { [weak self] in
            let descriptor = backend.findDevice(orderedUIDs: preferredUIDs)
            if let descriptor, descriptor.isAlive {
                let preWatchHook = self?.machineLock.withLock { $0.testingBeforePreOpenWatchHook }
                preWatchHook?(descriptor.deviceID)
            }
            let result = WorkerResult.found(
                attemptID: attemptID,
                token: token,
                serviceGeneration: serviceGen,
                eventGeneration: eventGen,
                descriptor: descriptor,
                completion: completion
            )
            guard let self else {
                result.cleanupAndComplete()
                return
            }
            self.enqueueWorkerResult(result)
        }
    }

    private func launchWatchInstallOnProbeQueue(
        token: UInt64,
        target: WatchTarget,
        eventGen: UInt64
    ) {
        let attemptID = controller.currentAttemptID
        guard let forwardingEnabled = deviceWatch.beginInstall(attemptID: attemptID, target: target) else {
            return
        }

        let backend = self.backend
        let completion = makeProbeCompletionSignalOnControlQueue()

        probeQueue.async { [weak self] in
            let guardedHandler: @Sendable (BackendEvent) -> Void = { [weak self] event in
                guard forwardingEnabled.withLock({ $0 }) else { return }
                self?.enqueueBackendEvent(event, sourceServiceGeneration: target.serviceGeneration)
            }

            let installResult: Result<ListenerResource, Error>
            do {
                let registration = try backend.installDeviceListeners(
                    deviceID: target.deviceID,
                    serviceGeneration: target.serviceGeneration,
                    handler: guardedHandler
                )
                let resource = ListenerResource(
                    target: target,
                    registration: registration,
                    backend: backend,
                    forwardingEnabled: forwardingEnabled
                )
                installResult = .success(resource)
            } catch {
                forwardingEnabled.withLock { $0 = false }
                installResult = .failure(error)
            }

            let result = WorkerResult.watchInstalled(
                attemptID: attemptID,
                token: token,
                serviceGeneration: target.serviceGeneration,
                deviceID: target.deviceID,
                eventGeneration: eventGen,
                result: installResult,
                completion: completion
            )
            guard let self else {
                result.cleanupAndComplete()
                return
            }
            self.enqueueWorkerResult(result)
        }
    }

    private func ensureAliveReadInFlightOnControlQueue(
        token: UInt64,
        target: WatchTarget,
        registrationID: UInt64,
        eventGen: UInt64
    ) {
        let attemptID = controller.currentAttemptID
        if let existing = controller.inFlightAliveRead,
           existing.attemptID == attemptID,
           existing.token == token,
           existing.target == target,
           existing.registrationID == registrationID,
           existing.eventGeneration == eventGen {
            return
        }

        controller.inFlightAliveRead = InFlightAliveRead(
            attemptID: attemptID,
            token: token,
            target: target,
            registrationID: registrationID,
            eventGeneration: eventGen
        )

        let backend = self.backend
        let completion = makeProbeCompletionSignalOnControlQueue()

        probeQueue.async { [weak self] in
            let alive = backend.isDeviceAlive(deviceID: target.deviceID)
            let result = WorkerResult.livenessRead(
                attemptID: attemptID,
                token: token,
                serviceGeneration: target.serviceGeneration,
                deviceID: target.deviceID,
                registrationID: registrationID,
                eventGeneration: eventGen,
                alive: alive,
                completion: completion
            )
            guard let self else {
                result.cleanupAndComplete()
                return
            }
            self.enqueueWorkerResult(result)
        }
    }

    private func launchOpenWorkerOnOpenQueue(
        attemptID: UInt64,
        token: UInt64,
        serviceGen: UInt64,
        eventGen: UInt64,
        descriptor: AudioDeviceDescriptor,
        isRebuild: Bool
    ) {
        let hooks: (
            onBegin: (@Sendable (UInt64) -> Void)?,
            onEnd: (@Sendable (UInt64) -> Void)?
        )? = machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  m.latestCommandToken == token,
                  m.eventGeneration == eventGen,
                  m.serviceGeneration == serviceGen,
                  m.runningOpenWorkerAttemptID == nil else {
                return nil
            }
            m.runningOpenWorkerAttemptID = attemptID
            m.hasPendingOpen = false
            m.permittedOpenAttemptID = attemptID
            return (m.testingOnWorkerBegin, m.testingOnWorkerEnd)
        }

        guard let hooks else { return }

        controller.inFlightOpen = InFlightOpen(
            attemptID: attemptID,
            token: token,
            serviceGeneration: serviceGen,
            descriptor: descriptor,
            eventGeneration: eventGen
        )

        hooks.onBegin?(attemptID)

        let completion = OnceSignal {
            hooks.onEnd?(attemptID)
        }

        let backend = self.backend
        let rtStateBox = self.rtStateBox
        let openQueue = self.openQueue
        let preferredUIDs = self.preferredDeviceUIDs
        let requiredUID = descriptor.uid
        let clientFormat = Self.clientFormat

        openQueue.async { [weak self] in
            openQueue.setSpecific(key: Self.workerAttemptKey.key, value: attemptID)
            defer { openQueue.setSpecific(key: Self.workerAttemptKey.key, value: nil) }

            let checkStillValid: @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.machineLock.withLock { m in
                    guard !m.isTornDown,
                          m.permittedOpenAttemptID == attemptID,
                          m.eventGeneration == eventGen,
                          m.serviceGeneration == serviceGen,
                          m.wanted,
                          m.latestCommandToken == token else {
                        return false
                    }
                    return true
                }
            }

            let deliverOutcome: (OpenWorkerOutcome) -> Void = { [weak self] outcome in
                let result = WorkerResult.openFinished(
                    attemptID: attemptID,
                    token: token,
                    serviceGeneration: serviceGen,
                    deviceID: descriptor.deviceID,
                    eventGeneration: eventGen,
                    isRebuild: isRebuild,
                    outcome: outcome,
                    completion: completion
                )
                guard let self else {
                    result.cleanupAndComplete()
                    return
                }
                self.enqueueWorkerResult(result)
            }

            guard checkStillValid() else {
                deliverOutcome(.cancelled)
                return
            }

            // Step 1: Open the AUHAL unit (potentially blocking on TCC; `self` is NOT retained).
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
                    deliverOutcome(.cancelled)
                    return
                }
                deliverOutcome(.backendError(error))
                return
            }

            let unitResource = UnitResource(
                unit: unit,
                rtStateBox: rtStateBox
            )

            // Step 2: Defense-in-depth read-back check; never start an unbound or mismatched unit.
            let verifiedBoundID = unit.readBoundDeviceID()
            guard checkStillValid() else {
                unitResource.dispose()
                deliverOutcome(.cancelled)
                return
            }
            guard verifiedBoundID != AudioObjectID(kAudioObjectUnknown),
                  verifiedBoundID == descriptor.deviceID,
                  unit.deviceUID == requiredUID else {
                unitResource.dispose()
                let err = OutputBackendError.startRefusedUnbound(
                    expected: descriptor.deviceID,
                    actual: verifiedBoundID
                )
                deliverOutcome(.unboundFailure(reason: err.description))
                return
            }

            // Step 3: Start hardware with final attempt/eventGeneration check immediately before start.
            mic_output_rt_set_render_enabled(rtStateBox.raw, false)
            do {
                try unit.start(beforeHardwareStart: checkStillValid)
            } catch OutputBackendError.startCancelled {
                unitResource.dispose()
                deliverOutcome(.cancelled)
                return
            } catch {
                unitResource.dispose()
                guard checkStillValid() else {
                    deliverOutcome(.cancelled)
                    return
                }
                deliverOutcome(.backendError(error))
                return
            }

            // Step 4: Post-start revalidation of bound ID, exact UID, liveness, capabilities, and format.
            guard checkStillValid() else {
                unitResource.dispose()
                deliverOutcome(.cancelled)
                return
            }

            let postStartBoundID = unit.readBoundDeviceID()
            let liveDescriptor = backend.findDevice(orderedUIDs: preferredUIDs)

            guard checkStillValid() else {
                unitResource.dispose()
                deliverOutcome(.cancelled)
                return
            }

            guard let live = liveDescriptor,
                  live.uid == requiredUID,
                  live.deviceID == descriptor.deviceID,
                  Self.isValidCapabilities(live) else {
                unitResource.dispose()
                deliverOutcome(.postStartDeviceLost(liveDescriptor: liveDescriptor))
                return
            }

            let boundMatches = postStartBoundID != AudioObjectID(kAudioObjectUnknown)
                && postStartBoundID == descriptor.deviceID
                && unit.deviceUID == requiredUID
            guard boundMatches else {
                unitResource.dispose()
                let err = OutputBackendError.bindingVerificationFailed(
                    expected: descriptor.deviceID,
                    actual: postStartBoundID,
                    uid: unit.deviceUID
                )
                deliverOutcome(.unboundFailure(reason: err.description))
                return
            }

            let expectedBufferFrames = unit.deviceBufferFrames > 0 ? unit.deviceBufferFrames : descriptor.bufferFrameSize
            if live.sampleRate != descriptor.sampleRate || live.bufferFrameSize != expectedBufferFrames {
                unitResource.dispose()
                deliverOutcome(.needsRebuild)
                return
            }

            let committedDescriptor = AudioDeviceDescriptor(
                deviceID: descriptor.deviceID,
                uid: descriptor.uid,
                isAlive: descriptor.isAlive,
                outputChannels: descriptor.outputChannels,
                sampleRate: descriptor.sampleRate,
                streamFormatValid: descriptor.streamFormatValid,
                bufferFrameSize: expectedBufferFrames,
                deviceLatencyFrames: descriptor.deviceLatencyFrames,
                safetyOffsetFrames: descriptor.safetyOffsetFrames,
                streamLatencyFrames: descriptor.streamLatencyFrames
            )
            deliverOutcome(.readyToCommit(unitResource: unitResource, descriptor: committedDescriptor))
        }
    }

    // MARK: - Unit Commit & Abort (controlQueue)

    private func commitOpenedUnitOnControlQueue(
        attemptID: UInt64,
        token: UInt64,
        serviceGeneration: UInt64,
        expectedEventGeneration: UInt64,
        isRebuild: Bool,
        unitResource: UnitResource,
        descriptor: AudioDeviceDescriptor,
        completion: OnceSignal
    ) {
        let canProceedToDrainStop: Bool = machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  m.latestCommandToken == token,
                  m.pendingItems.isEmpty,
                  m.eventGeneration == expectedEventGeneration,
                  m.serviceGeneration == serviceGeneration,
                  case .starting(let phaseToken) = m.phase,
                  phaseToken == token else {
                return false
            }
            return true
        }

        guard canProceedToDrainStop else {
            abortCommitOnControlQueue(
                attemptID: attemptID,
                unitResource: unitResource,
                willStartWasEmitted: false,
                completion: completion
            )
            return
        }

        // Quiesce drain timer AFTER unit.start() succeeded, BEFORE `.willStart(onDevice: true)`.
        suppressDrainForCommit = true
        stopDrainTimerIfActiveOnControlQueue(emitWillStop: true)

        let unit = unitResource.unit
        let canEmitWillStart: Bool = machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  m.latestCommandToken == token,
                  m.pendingItems.isEmpty,
                  m.eventGeneration == expectedEventGeneration,
                  m.serviceGeneration == serviceGeneration,
                  case .starting(let phaseToken) = m.phase,
                  phaseToken == token else {
                return false
            }
            m.metadata.sampleRate = unit.deviceSampleRate
            m.metadata.bufferFrames = unit.deviceBufferFrames
            m.metadata.boundDeviceID = descriptor.deviceID
            m.metadata.boundDeviceUID = descriptor.uid
            m.timing = unit.timing
            return true
        }

        guard canEmitWillStart else {
            suppressDrainForCommit = false
            abortCommitOnControlQueue(
                attemptID: attemptID,
                unitResource: unitResource,
                willStartWasEmitted: false,
                completion: completion
            )
            return
        }

        // Synchronously deliver `.willStart(..., onDevice: true)` BEFORE enabling render callbacks.
        emitStreamEvent(.willStart(unit.timing, onDevice: true))
        suppressDrainForCommit = false

        // Atomically verify no event/command arrived during `.willStart`, enable render, and publish `.running`.
        let committed: Bool = machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  m.latestCommandToken == token,
                  m.pendingItems.isEmpty,
                  m.eventGeneration == expectedEventGeneration,
                  m.serviceGeneration == serviceGeneration,
                  case .starting(let phaseToken) = m.phase,
                  phaseToken == token else {
                return false
            }

            if isRebuild || m.hasStartedOnDeviceSinceStop {
                m.metadata.rebuildCount &+= 1
            }
            m.hasStartedOnDeviceSinceStop = true
            m.runningOpenWorkerAttemptID = nil
            m.permittedOpenAttemptID = nil
            m.hasPendingOpen = false
            m.phase = .running(
                ActiveDevice(
                    attemptID: attemptID,
                    token: token,
                    eventGeneration: expectedEventGeneration,
                    unitResource: unitResource,
                    descriptor: descriptor
                )
            )
            mic_output_rt_set_render_enabled(rtStateBox.raw, true)
            publishStateLocked(token: token, state: .running, state: &m)
            return true
        }

        if committed {
            controller.clearSessionTracking()
            controller.confirmedDiscovery = ConfirmedDiscovery(
                serviceGeneration: serviceGeneration,
                eventGeneration: expectedEventGeneration,
                descriptor: descriptor
            )
            startWatchdogOnControlQueue(attemptID: attemptID)
            completion.fire()
            return
        }

        abortCommitOnControlQueue(
            attemptID: attemptID,
            unitResource: unitResource,
            willStartWasEmitted: true,
            completion: completion
        )
    }

    private func abortCommitOnControlQueue(
        attemptID: UInt64,
        unitResource: UnitResource,
        willStartWasEmitted: Bool,
        completion: OnceSignal
    ) {
        mic_output_rt_set_render_enabled(rtStateBox.raw, false)

        let tornDown: Bool = machineLock.withLock { m in
            if m.permittedOpenAttemptID == attemptID {
                m.permittedOpenAttemptID = nil
            }
            switch m.phase {
            case .running, .detachingRunningLoss:
                break
            case .starting, .stopped, .deviceMissing, .failed:
                m.metadata.clearDevice()
                m.timing = Self.drainTiming
            }
            return m.isTornDown
        }

        unitResource.dispose()

        if willStartWasEmitted && !tornDown {
            emitStreamEvent(.willStop)
        }

        releaseOpenWorkerSlotLocked(attemptID: attemptID)
        completion.fire()

        guard !tornDown else { return }
        syncDrainTimerOnControlQueue()
    }

    // MARK: - System HAL Listeners & Event Ingestion

    private func ensureSystemListenersOnControlQueue(for serviceGeneration: UInt64) throws {
        guard systemListenersInstalledGeneration != serviceGeneration else { return }
        if systemListenersInstalledGeneration != nil {
            backend.removeSystemListeners()
            systemListenersInstalledGeneration = nil
        }
        try backend.installSystemListeners { [weak self] event in
            self?.enqueueBackendEvent(event, sourceServiceGeneration: nil)
        }
        systemListenersInstalledGeneration = serviceGeneration
    }

    private func removeSystemListenersOnControlQueue() {
        guard systemListenersInstalledGeneration != nil else { return }
        backend.removeSystemListeners()
        systemListenersInstalledGeneration = nil
    }

    private func enqueueBackendEvent(_ event: BackendEvent, sourceServiceGeneration: UInt64?) {
        let shouldDispatch: Bool = machineLock.withLock { m in
            guard !m.isTornDown else {
                m.testingOnBackendEventAccepted?(event, 0, false)
                return false
            }
            if let sourceGen = sourceServiceGeneration, sourceGen < m.serviceGeneration {
                return false
            }
            m.testingMachineSeq &+= 1
            let seq = m.testingMachineSeq
            m.eventGeneration &+= 1
            if case .audioServiceRestarted = event {
                m.pendingNotifications.removeAll { notification in
                    if case .deviceReturned = notification { return true }
                    return false
                }
            }
            m.pendingItems.append(.backendEvent(event))
            m.testingOnBackendEventAccepted?(event, seq, true)
            return claimControlDrainLocked(&m)
        }
        if shouldDispatch {
            dispatchControlDrain()
        }
    }

    private static func isValidCapabilities(_ descriptor: AudioDeviceDescriptor) -> Bool {
        KnownOutputDevices.isUsable(descriptor)
    }

    // MARK: - Bounded Preferred-Device Recovery Recheck (Fallback / Unavailable Only)

    internal var testingIsPreferredRecheckArmed: Bool {
        if DispatchQueue.getSpecific(key: controlQueueKey) != nil {
            return preferredRecheckTimer != nil
        }
        return controlQueue.sync { preferredRecheckTimer != nil }
    }

    private func shouldRunPreferredRecheckOnControlQueue() -> Bool {
        let primaryUID = preferredDeviceUIDs.first
        return machineLock.withLock { m in
            guard !m.isTornDown, m.wanted else { return false }
            switch m.phase {
            case .running(let active):
                guard let primaryUID else { return false }
                return active.descriptor.uid != primaryUID
            case .deviceMissing, .failed:
                return true
            case .stopped, .starting, .detachingRunningLoss:
                return false
            }
        }
    }

    private func syncPreferredRecheckTimerOnControlQueue() {
        guard shouldRunPreferredRecheckOnControlQueue() else {
            stopPreferredRecheckTimerOnControlQueue()
            return
        }
        guard preferredRecheckTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        let intervalNs = preferredRecheckIntervalNs
        let leewayNs = min(UInt64(250_000_000), max(UInt64(1_000_000), intervalNs / 10))
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(intervalNs)),
            repeating: .nanoseconds(Int(intervalNs)),
            leeway: .nanoseconds(Int(leewayNs))
        )
        timer.setEventHandler { [weak self] in
            self?.handlePreferredRecheckTickOnControlQueue()
        }
        preferredRecheckTimer = timer
        timer.resume()
    }

    private func stopPreferredRecheckTimerOnControlQueue() {
        if let timer = preferredRecheckTimer {
            timer.setEventHandler {}
            timer.cancel()
            preferredRecheckTimer = nil
        }
    }

    private func handlePreferredRecheckTickOnControlQueue() {
        guard shouldRunPreferredRecheckOnControlQueue() else {
            stopPreferredRecheckTimerOnControlQueue()
            return
        }
        guard !preferredRecheckInFlight, controller.inFlightFind == nil else {
            return
        }

        let serviceGen = controller.serviceGeneration
        let backend = self.backend
        let preferredUIDs = self.preferredDeviceUIDs
        preferredRecheckInFlight = true

        probeQueue.async { [weak self] in
            let candidate = backend.findDevice(orderedUIDs: preferredUIDs)
            guard let self else { return }
            self.controlQueue.async { [weak self] in
                guard let self else { return }
                self.preferredRecheckInFlight = false
                guard self.controller.serviceGeneration == serviceGen,
                      self.shouldRunPreferredRecheckOnControlQueue() else {
                    self.syncPreferredRecheckTimerOnControlQueue()
                    return
                }
                guard let candidate, KnownOutputDevices.isUsable(candidate) else {
                    return
                }

                let phase: Phase? = self.machineLock.withLock { m in
                    guard !m.isTornDown, m.wanted else { return nil }
                    return m.phase
                }
                switch phase {
                case .running(let active):
                    if candidate.uid != active.descriptor.uid {
                        self.enqueueBackendEvent(.deviceListChanged, sourceServiceGeneration: serviceGen)
                    }
                case .deviceMissing, .failed:
                    if let failed = self.controller.failedDescriptor,
                       failed.serviceGeneration == serviceGen,
                       failed.deviceID == candidate.deviceID,
                       failed.failedWhileUsable {
                        return
                    }
                    if let reported = self.controller.reportedReturn,
                       reported.serviceGeneration == serviceGen,
                       reported.descriptor.deviceID == candidate.deviceID {
                        return
                    }
                    self.enqueueBackendEvent(.deviceListChanged, sourceServiceGeneration: serviceGen)
                default:
                    break
                }
            }
        }
    }

    // MARK: - Render Callback Watchdog (controlQueue-only, CLOCK_UPTIME_RAW)

    private func readWatchdogCallbackCount() -> UInt64 {
        if let watchdogCallbackCount {
            return watchdogCallbackCount()
        }
        return mic_output_rt_callback_count(rtStateBox.raw)
    }

    private func startWatchdogOnControlQueue(attemptID: UInt64) {
        stopWatchdogOnControlQueue()
        watchdogAttemptID = attemptID
        watchdogLastCallbackCount = readWatchdogCallbackCount()
        watchdogLastProgressNs = watchdogNowNs()

        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        let intervalNs = watchdogIntervalNs
        let leewayNs = min(UInt64(50_000_000), max(UInt64(1_000_000), intervalNs / 10))
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(intervalNs)),
            repeating: .nanoseconds(Int(intervalNs)),
            leeway: .nanoseconds(Int(leewayNs))
        )
        timer.setEventHandler { [weak self] in
            self?.handleWatchdogTickOnControlQueue(expectedAttemptID: attemptID)
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func stopWatchdogOnControlQueue() {
        watchdogAttemptID = nil
        if let timer = watchdogTimer {
            timer.setEventHandler {}
            timer.cancel()
            watchdogTimer = nil
        }
    }

    private func handleWatchdogTickOnControlQueue(expectedAttemptID: UInt64) {
        guard watchdogAttemptID == expectedAttemptID else { return }

        enum TickCheck {
            case running(active: ActiveDevice, eventGen: UInt64)
            case deferForPending
            case disarm
        }

        let check: TickCheck = machineLock.withLock { m in
            guard !m.isTornDown,
                  m.wanted,
                  case .running(let active) = m.phase,
                  active.attemptID == expectedAttemptID else {
                return .disarm
            }
            guard m.pendingItems.isEmpty, m.pendingWorkerResults.isEmpty else {
                return .deferForPending
            }
            return .running(active: active, eventGen: m.eventGeneration)
        }

        switch check {
        case .disarm:
            stopWatchdogOnControlQueue()
        case .deferForPending:
            return
        case .running(let active, let eventGen):
            let nowNs = watchdogNowNs()
            let count = readWatchdogCallbackCount()
            if count != watchdogLastCallbackCount {
                watchdogLastCallbackCount = count
                watchdogLastProgressNs = watchdogNowNs()
                return
            }
            let stalledNs = nowNs >= watchdogLastProgressNs ? (nowNs - watchdogLastProgressNs) : 0
            guard stalledNs >= watchdogStallThresholdNs else { return }

            if detachRunningUnitForLossOnControlQueue(
                active: active,
                expectedEventGen: eventGen,
                retainWatch: false,
                watchdogFailureReason: "Render callback watchdog expired",
                watchdogExpectedCallbackCount: count
            ) {
                drainControlQueue()
            }
        }
    }

    // MARK: - Drain Timer Lifecycle — Preserved Unchanged

    private func isActivelyRenderingOnDevice() -> Bool {
        machineLock.withLock { m in
            if case .running = m.phase { return true }
            if case .detachingRunningLoss(_, let willStopPending) = m.phase, willStopPending {
                return true
            }
            return m.pendingItems.contains { item in
                if case .action(.stop(_, let unitToStop?)) = item {
                    return unitToStop.emitWillStop
                }
                return false
            }
        }
    }

    private func syncDrainTimerOnControlQueue() {
        let tornDown = machineLock.withLock { $0.isTornDown }
        if tornDown {
            stopDrainTimerIfActiveOnControlQueue(emitWillStop: false)
            return
        }

        if hasPull && !isActivelyRenderingOnDevice() && !suppressDrainForCommit {
            ensureDrainTimerRunningOnControlQueue()
        } else if !hasPull {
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

        let tornDown = machineLock.withLock { $0.isTornDown }
        guard hasPull && !tornDown && !isActivelyRenderingOnDevice() && !suppressDrainForCommit else {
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
        drainQueue.sync {}

        if emitWillStop {
            emitStreamEvent(.willStop)
        }
    }

    // MARK: - Ordered State & Stream Event Publication

    private func publishStateLocked(token: UInt64, state: OutputState, state m: inout SharedState) {
        guard !m.isTornDown, m.latestCommandToken == token else { return }
        m.reportedState = state
        if m.lastNotifiedToken == token && m.lastNotifiedState == state {
            return
        }
        m.lastNotifiedToken = token
        m.lastNotifiedState = state
        let publishedNs = DispatchTime.now().uptimeNanoseconds
        m.testingMachineSeq &+= 1
        let seq = m.testingMachineSeq
        enqueueNotificationLocked(.state(token, state, publishedNs: publishedNs, machineSeq: seq), state: &m)
    }

    private func enqueueDeviceReturnedLocked(token: UInt64, serviceGeneration: UInt64, state m: inout SharedState) {
        let enqueuedNs = DispatchTime.now().uptimeNanoseconds
        m.testingMachineSeq &+= 1
        let seq = m.testingMachineSeq
        enqueueNotificationLocked(
            .deviceReturned(token: token, serviceGeneration: serviceGeneration, enqueuedNs: enqueuedNs, machineSeq: seq),
            state: &m
        )
    }

    private func enqueueNotificationLocked(_ notification: Notification, state m: inout SharedState) {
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
                guard !m.isTornDown else {
                    m.drainingNotifications = false
                    return nil
                }
                while !m.pendingNotifications.isEmpty {
                    let item = m.pendingNotifications.removeFirst()
                    if case .deviceReturned(let token, let serviceGeneration, _, _) = item {
                        guard m.wanted,
                              m.latestCommandToken == token,
                              m.serviceGeneration == serviceGeneration else {
                            continue
                        }
                    }
                    return (item, m.testingOnPublishedNotification, m.onState, m.onDeviceReturned)
                }
                m.drainingNotifications = false
                return nil
            }

            guard let (notification, testingObserver, onStateHandler, onDeviceReturnedHandler) = next else {
                return
            }

            switch notification {
            case .state(let token, let state, let publishedNs, let machineSeq):
                testingObserver?(.state(token: token, state: state, publishedNs: publishedNs, machineSeq: machineSeq))
                onStateHandler?(token, state)
            case .deviceReturned(_, _, let enqueuedNs, let machineSeq):
                testingObserver?(.deviceReturned(enqueuedNs: enqueuedNs, machineSeq: machineSeq))
                onDeviceReturnedHandler?()
            }
        }
    }

    private func emitStreamEvent(_ event: StreamEvent) {
        let handler = machineLock.withLock { $0.isTornDown ? nil : $0.onStreamEvent }
        handler?(event)
    }
}
