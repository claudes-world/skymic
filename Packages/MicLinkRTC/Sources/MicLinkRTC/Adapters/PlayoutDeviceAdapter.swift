// SPDX-License-Identifier: MIT

import AudioToolbox
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

/// Dedicated single-OS-thread 10 ms drain runner that pulls and discards playout frames
/// while a receiver link is unrouted or while `LoopbackOutput` is not running.
///
/// Honors R1–R4 & `RTCAudioDevice.h` invariants:
/// - Always runs on ONE consistent OS thread per start/stop cycle.
/// - Preallocates one fixed discard buffer at init (zero allocations per tick).
/// - `requestStop()` is strictly nonblocking; `start()` never waits on a stopping run.
/// - Invokes `onRunExited` after clearing run state so `PlayoutRouter.reconcile` retries pending transitions.
/// - Only the background reclaimer calls `waitUntilStopped()`.
final class PlayoutDrainRunner: @unchecked Sendable {
    private final class Run: @unchecked Sendable {
        let stopRequested = RTAtomicInt32(0)
        let wakeSemaphore = DispatchSemaphore(value: 0)
        let exitGroup = DispatchGroup()

        init() {
            self.exitGroup.enter()
        }
    }

    private struct RunnerState {
        var activeRun: Run?
        var stoppingRun: Run?
        var onRunExited: (@Sendable () -> Void)?
    }

    private let format: PCMFormat
    private let framesPerTick: Int
    private let discardBuffer: UnsafeMutablePointer<Int16>
    private let discardBufferSampleCount: Int
    private let pull: @Sendable (UnsafeMutablePointer<Int16>, Int, PCMFormat) -> Void

    private let ticksCounter = RTAtomicInt64(0)
    private let lock = OSAllocatedUnfairLock<RunnerState>(initialState: RunnerState())

    init(
        format: PCMFormat = PCMFormat(sampleRate: 48_000, channels: 2),
        framesPerTick: Int = 480,
        pull: @escaping @Sendable (UnsafeMutablePointer<Int16>, Int, PCMFormat) -> Void
    ) {
        self.format = format
        self.framesPerTick = framesPerTick
        let sampleCount = max(1, framesPerTick * max(1, format.channels))
        self.discardBufferSampleCount = sampleCount
        let buf = UnsafeMutablePointer<Int16>.allocate(capacity: sampleCount)
        buf.initialize(repeating: 0, count: sampleCount)
        self.discardBuffer = buf
        self.pull = pull
    }

    deinit {
        // `runLoop`'s Thread retains `self`, so `deinit` only runs once no drain thread is executing.
        discardBuffer.deinitialize(count: discardBufferSampleCount)
        discardBuffer.deallocate()
    }

    var onRunExited: (@Sendable () -> Void)? {
        get { lock.withLock { $0.onRunExited } }
        set { lock.withLock { $0.onRunExited = newValue } }
    }

    var tickCount: Int64 { ticksCounter.load() }

    var isRunning: Bool {
        lock.withLock { $0.activeRun != nil }
    }

    /// True if a drain thread is either actively running or still exiting its last callback.
    var isAlive: Bool {
        lock.withLock { $0.activeRun != nil || $0.stoppingRun != nil }
    }

    /// Starts the drain thread if idle. Never blocks waiting for a stopping run; returns `false`
    /// if a previous run is still exiting (reconcile retries automatically via `onRunExited`).
    @discardableResult
    func start() -> Bool {
        let runToSpawn: Run? = lock.withLock { state in
            if state.activeRun != nil { return nil }
            if state.stoppingRun != nil { return nil }
            let run = Run()
            state.activeRun = run
            return run
        }
        guard let run = runToSpawn else {
            return isRunning
        }
        let thread = Thread { [self] in
            self.runLoop(run: run)
        }
        thread.name = "MicLinkRTC.PlayoutDrain"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    /// Requests stop without waiting (safe from any thread including ADM and `controlQueue`).
    func requestStop() {
        let runToWake: Run? = lock.withLock { state in
            guard let active = state.activeRun else { return nil }
            state.activeRun = nil
            state.stoppingRun = active
            active.stopRequested.store(1)
            return active
        }
        runToWake?.wakeSemaphore.signal()
    }

    /// Waits without deadline until any active or stopping drain thread exits.
    /// Called ONLY on `PlayoutRouter.reclaimQueue` (or standalone unit tests).
    func waitUntilStopped() {
        while true {
            requestStop()
            let pending: Run? = lock.withLock { $0.stoppingRun ?? $0.activeRun }
            guard let pending else { return }
            pending.exitGroup.wait()
        }
    }

    private func runLoop(run: Run) {
        #if DEBUG
        PlayoutResourceAccounting.shared.drainThreadStarted()
        #endif
        defer {
            let exitCallback: (@Sendable () -> Void)? = lock.withLock { state in
                if state.activeRun === run { state.activeRun = nil }
                if state.stoppingRun === run { state.stoppingRun = nil }
                return state.onRunExited
            }
            run.exitGroup.leave()
            #if DEBUG
            PlayoutResourceAccounting.shared.drainThreadExited()
            #endif
            exitCallback?()
        }

        let periodNs: UInt64 = 10_000_000 // 10 ms
        var nextDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ periodNs

        while run.stopRequested.load() == 0 {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs < nextDeadlineNs {
                let waitResult = run.wakeSemaphore.wait(timeout: DispatchTime(uptimeNanoseconds: nextDeadlineNs))
                if waitResult == .success || run.stopRequested.load() != 0 {
                    break
                }
            }
            guard run.stopRequested.load() == 0 else { break }

            pull(discardBuffer, framesPerTick, format)
            ticksCounter.addAndFetch(1)

            let afterNs = DispatchTime.now().uptimeNanoseconds
            let candidate = nextDeadlineNs &+ periodNs
            nextDeadlineNs = (candidate <= afterNs) ? (afterNs &+ periodNs) : candidate
        }
    }
}

/// Lock-free, allocation-free playout pull core captured by `PlayoutPull` and `PlayoutDrainRunner`.
final class PlayoutPullCore: @unchecked Sendable {
    private static let timestampFlags = AudioTimeStampFlags(
        rawValue: AudioTimeStampFlags.hostTimeValid.rawValue | AudioTimeStampFlags.sampleTimeValid.rawValue
    )

    let lifecycleState = RTAtomicInt32(AdapterLifecycleState.installed.rawValue)
    let lease = RTQuiescableLease()
    let sampleTimeCounter = RTAtomicInt64(0)
    let pulledCallbacksCounter = RTAtomicInt64(0)
    let pulledFramesCounter = RTAtomicInt64(0)
    let nonSilentCallbacksCounter = RTAtomicInt64(0)
    let formatMismatchCallbacksCounter = RTAtomicInt64(0)

    // Mutated strictly while `lease` is inactive and `lease.inFlightCount == 0`.
    /// Short leaf lock serializing non-RT control/reclaim mutations ONLY while `lease.inFlightCount == 0`.
    /// NEVER acquired on `pullOnAudioThread` (audio RT path remains 100% lock-free).
    private let configLock = OSAllocatedUnfairLock<Void>(initialState: ())

    var getPlayoutBlock: LKRTCAudioDeviceGetPlayoutDataBlock?
    var linkAuthWordPointer: UnsafeMutablePointer<Int64>?
    var retainedAuthBoxes: [AnyObject] = []
    var expectedSampleRate: Double = 48_000
    var expectedChannels: Int = 2

    var isRetired: Bool {
        lifecycleState.load() != AdapterLifecycleState.installed.rawValue
    }

    var lifecycle: AdapterLifecycleState {
        AdapterLifecycleState(rawValue: lifecycleState.load()) ?? .retired
    }

    /// R1: One atomic retirement step (no lock, no queue, no wait).
    /// Every subsequent callback entry outputs silence immediately.
    @discardableResult
    func retireAtomically() -> Bool {
        lease.deactivate()
        return lifecycleState.compareExchange(
            expected: AdapterLifecycleState.installed.rawValue,
            desired: AdapterLifecycleState.retired.rawValue
        )
    }

    /// Nonblocking configure: succeeds only if not retired and zero callbacks are currently in flight.
    @discardableResult
    func configureIfQuiescent(
        getPlayoutBlock: LKRTCAudioDeviceGetPlayoutDataBlock?,
        format: PCMFormat
    ) -> Bool {
        configLock.withLockUnchecked {
            guard !isRetired else { return false }
            lease.deactivate()
            guard lease.inFlightCount == 0 else { return false }
            self.getPlayoutBlock = getPlayoutBlock
            self.expectedSampleRate = format.sampleRate
            self.expectedChannels = format.channels
            return true
        }
    }

    /// Nonblocking authorization pointer bind (called at link init before playout starts).
    @discardableResult
    func setLinkAuthWordPointerIfQuiescent(
        _ pointer: UnsafeMutablePointer<Int64>?,
        retainedBoxes: [AnyObject] = []
    ) -> Bool {
        configLock.withLockUnchecked {
            guard !isRetired else { return false }
            let wasActive = lease.isActive
            lease.deactivate()
            guard lease.inFlightCount == 0 else { return false }
            self.linkAuthWordPointer = pointer
            self.retainedAuthBoxes = retainedBoxes
            if wasActive && !isRetired {
                lease.activate()
            }
            return true
        }
    }

    /// Nonblocking check-and-reclaim for `PlayoutRouter.reclaimQueue` (avoids head-of-line blocking
    /// if another retired adapter has a permanently stalled callback).
    @discardableResult
    func tryReclaimIfDrained() -> Bool {
        configLock.withLockUnchecked {
            if lifecycleState.load() == AdapterLifecycleState.reclaimed.rawValue {
                return true
            }
            lease.deactivate()
            guard lease.inFlightCount == 0 else { return false }
            self.getPlayoutBlock = nil
            self.linkAuthWordPointer = nil
            self.retainedAuthBoxes = []
            lifecycleState.store(AdapterLifecycleState.reclaimed.rawValue)
            return true
        }
    }

    /// R2: Called ONLY on the serial background reclaimer (holding NO lock and NO other queue).
    /// Waits without deadline until all in-flight pulls exit, clears pointers, and marks `.reclaimed`.
    func reclaimAfterDrain() {
        _ = lease.deactivateAndQuiesce(timeoutNs: nil, isInterrupted: nil)
        _ = tryReclaimIfDrained()
    }

    /// Direct lock-free, allocation-free audio pull entry point (callable from IO thread or drain thread).
    @inline(__always)
    func pullOnAudioThread(
        buffer: UnsafeMutablePointer<Int16>,
        frames: Int,
        format: PCMFormat,
        enforceAuthorization: Bool = true
    ) {
        guard frames > 0, format.channels > 0 else { return }
        let sampleCount = frames &* format.channels
        let byteCount = sampleCount &* MemoryLayout<Int16>.size

        guard lifecycleState.load() == AdapterLifecycleState.installed.rawValue,
              lease.tryEnter() else {
            memset(buffer, 0, byteCount)
            return
        }
        defer { lease.exit() }

        #if DEBUG
        if enforceAuthorization {
            PlayoutResourceAccounting.shared.enterDevicePull()
        }
        defer {
            if enforceAuthorization {
                PlayoutResourceAccounting.shared.exitDevicePull()
            }
        }
        #endif

        guard let getPlayout = getPlayoutBlock,
              format.channels == expectedChannels,
              format.sampleRate == expectedSampleRate,
              byteCount > 0,
              byteCount <= Int(UInt32.max) else {
            formatMismatchCallbacksCounter.addAndFetch(1)
            memset(buffer, 0, byteCount)
            return
        }

        let authPtr = enforceAuthorization ? linkAuthWordPointer : nil
        let beforeWord: Int64 = (authPtr != nil) ? OSAtomicAdd64Barrier(0, authPtr!) : 1

        let samplePosition = sampleTimeCounter.addAndFetch(Int64(frames)) - Int64(frames)
        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mHostTime = mach_absolute_time()
        timestamp.mSampleTime = Double(samplePosition)
        timestamp.mFlags = Self.timestampFlags

        var bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: UInt32(format.channels),
                mDataByteSize: UInt32(byteCount),
                mData: UnsafeMutableRawPointer(buffer)
            )
        )

        let status = getPlayout(&flags, &timestamp, 0, UInt32(frames), &bufferList)
        if status != noErr {
            memset(buffer, 0, byteCount)
            return
        }

        pulledCallbacksCounter.addAndFetch(1)
        pulledFramesCounter.addAndFetch(Int64(frames))

        if !enforceAuthorization {
            return
        }

        if let authPtr {
            let afterWord = OSAtomicAdd64Barrier(0, authPtr)
            if (beforeWord & 1) == 0 || (afterWord & 1) == 0 || beforeWord != afterWord {
                memset(buffer, 0, byteCount)
                return
            }
        }

        var nonZero = false
        var sampleIndex = 0
        while sampleIndex < sampleCount {
            if buffer[sampleIndex] != 0 {
                nonZero = true
                break
            }
            sampleIndex &+= 1
        }
        if nonZero {
            nonSilentCallbacksCounter.addAndFetch(1)
        }
    }
}

/// Isolated per-link receive-only `LKRTCAudioDevice` for the Mac receiver (R1–R4).
public final class PlayoutDeviceAdapter: NSObject, LKRTCAudioDevice, @unchecked Sendable {
    public static let defaultTimerTiming = StreamTiming(
        PCMFormat(sampleRate: 48_000, channels: 2),
        buffer: 0.01,
        latency: 0
    )

    private static let standaloneReclaimQueue = DispatchQueue(
        label: "MicLinkRTC.PlayoutDeviceAdapter.standaloneReclaim",
        qos: .utility
    )

    private struct State: @unchecked Sendable {
        var timing: StreamTiming
        var initialized: Bool = false
        var playoutInitialized: Bool = false
        var playing: Bool = false
        var delegate: (any LKRTCAudioDeviceDelegate)?
        var getPlayoutBlock: LKRTCAudioDeviceGetPlayoutDataBlock?
        var boundAuthorization: LinkAudioAuthorization?
        var interruptionNotificationCount: Int = 0
        var parameterNotificationCount: Int = 0
        var manualDeviceModeForTesting: Bool = false
        weak var router: PlayoutRouter?
    }

    /// Leaf short lock (Level 4 in PlayoutRouter lock order): NEVER held across router, output, ADM, or waits.
    private let stateLock: OSAllocatedUnfairLock<State>
    private let core = PlayoutPullCore()
    private let drainRunner: PlayoutDrainRunner
    private let cachedPull: PlayoutPull
    private let deviceLeaseActiveAtomic = RTAtomicInt32(0)

    public init(
        router: PlayoutRouter? = nil,
        initialTiming: StreamTiming = PlayoutDeviceAdapter.defaultTimerTiming
    ) {
        self.stateLock = OSAllocatedUnfairLock(initialState: State(timing: initialTiming, router: router))
        self.core.expectedSampleRate = initialTiming.format.sampleRate
        self.core.expectedChannels = initialTiming.format.channels

        let pullCore = self.core
        self.cachedPull = { buffer, frames, format in
            pullCore.pullOnAudioThread(buffer: buffer, frames: frames, format: format, enforceAuthorization: true)
        }
        self.drainRunner = PlayoutDrainRunner(
            format: Self.defaultTimerTiming.format,
            framesPerTick: 480,
            pull: { buffer, frames, format in
                pullCore.pullOnAudioThread(buffer: buffer, frames: frames, format: format, enforceAuthorization: false)
            }
        )
        super.init()
        self.drainRunner.onRunExited = { [weak self] in
            guard let self else { return }
            let owner = self.stateLock.withLock { $0.router }
            owner?.scheduleReconcileAsync()
        }
    }

    deinit {
        retireAtomically()
        if core.lifecycle != .reclaimed {
            let coreRef = core
            let runnerRef = drainRunner
            Self.standaloneReclaimQueue.async {
                runnerRef.waitUntilStopped()
                coreRef.reclaimAfterDrain()
            }
        }
    }

    internal var lifecycle: AdapterLifecycleState { core.lifecycle }
    internal var isRetired: Bool { core.isRetired }
    internal var isDrainAlive: Bool { drainRunner.isAlive }
    internal var hasInFlightPulls: Bool { core.lease.inFlightCount > 0 }
    internal var isInManualDeviceModeForTesting: Bool { stateLock.withLock { $0.manualDeviceModeForTesting } }

    internal func bindRouter(_ router: PlayoutRouter) {
        stateLock.withLock { $0.router = router }
    }

    internal func bindLinkAuthorization(_ authorization: LinkAudioAuthorization) {
        stateLock.withLock { $0.boundAuthorization = authorization }
        _ = core.setLinkAuthWordPointerIfQuiescent(
            authorization.rawWordPointer,
            retainedBoxes: authorization.retainedAtomicBoxes
        )
    }

    private func markDeviceLeaseActive(_ active: Bool) {
        if active {
            if deviceLeaseActiveAtomic.compareExchange(expected: 0, desired: 1) {
                #if DEBUG
                PlayoutResourceAccounting.shared.deviceLeaseActivated()
                #endif
            }
        } else {
            if deviceLeaseActiveAtomic.compareExchange(expected: 1, desired: 0) {
                #if DEBUG
                PlayoutResourceAccounting.shared.deviceLeaseDeactivated()
                #endif
            }
        }
    }

    /// R1: One atomic step (no lock, no queue, no wait).
    @discardableResult
    internal func retireAtomically() -> Bool {
        let first = core.retireAtomically()
        drainRunner.requestStop()
        markDeviceLeaseActive(false)
        return first
    }

    internal func deactivateDeviceMode() {
        core.lease.deactivate()
        markDeviceLeaseActive(false)
    }

    internal func requestStopDrain() {
        drainRunner.requestStop()
    }

    /// Called strictly on `PlayoutRouter.transitionQueue` (holding NO lock and NO `controlQueue`)
    /// when `!isDrainAlive && !hasInFlightPulls`. Configures `timing` and runs ADM notifications.
    private func prepareModeOnTransitionQueue(timing: StreamTiming) -> Bool {
        guard !isRetired, !drainRunner.isAlive, core.lease.inFlightCount == 0 else {
            drainRunner.requestStop()
            return false
        }
        let snapshot = stateLock.withLockUnchecked { state -> (
            ok: Bool,
            delegate: (any LKRTCAudioDeviceDelegate)?,
            block: LKRTCAudioDeviceGetPlayoutDataBlock?
        ) in
            guard state.initialized, state.playing, !core.isRetired else { return (false, nil, nil) }
            state.timing = timing
            return (true, state.delegate, state.getPlayoutBlock)
        }
        guard snapshot.ok,
              let delegate = snapshot.delegate,
              core.configureIfQuiescent(getPlayoutBlock: snapshot.block, format: timing.format) else {
            return false
        }
        notifyOutputTransitionSynchronously(delegate: delegate)
        return !isRetired && isPlaying && !drainRunner.isAlive && core.lease.inFlightCount == 0
    }

    internal func configureAndNotifyForDeviceOnTransitionQueue(timing: StreamTiming) -> Bool {
        prepareModeOnTransitionQueue(timing: timing)
    }

    internal func activateDeviceLeaseOnTransitionQueue() -> Bool {
        guard !isRetired, isPlaying, !drainRunner.isAlive else { return false }
        core.lease.activate()
        markDeviceLeaseActive(true)
        if isRetired {
            deactivateDeviceMode()
            return false
        }
        return true
    }

    @discardableResult
    internal func startDrainModeOnTransitionQueue() -> Bool {
        guard prepareModeOnTransitionQueue(timing: Self.defaultTimerTiming) else { return false }
        core.lease.activate()
        if !drainRunner.start() {
            core.lease.deactivate()
            return false
        }
        return true
    }

    /// Standalone test helper preparing an unrouted adapter directly for single-pull unit tests.
    /// Never called by `PlayoutRouter`.
    internal func prepareForDeviceCallbacks(timing: StreamTiming) -> Bool {
        stateLock.withLock { $0.manualDeviceModeForTesting = true }
        let owner = stateLock.withLock { $0.router }
        owner?.waitForReconcileForTesting()
        drainRunner.waitUntilStopped()
        guard configureAndNotifyForDeviceOnTransitionQueue(timing: timing) else { return false }
        return activateDeviceLeaseOnTransitionQueue()
    }

    /// R2: Nonblocking check-and-reclaim returning retained references to release outside all locks/queues.
    /// Returns `nil` if the drain thread is still alive or any pull callback is in flight.
    internal func tryReclaimIfDrainedReturningReleased() -> [AnyObject]? {
        guard !drainRunner.isAlive else {
            drainRunner.requestStop()
            return nil
        }
        guard core.tryReclaimIfDrained() else { return nil }
        return detachControlReferences()
    }

    /// R2: Nonblocking check-and-reclaim used by `PlayoutRouter.reclaimQueue` so a permanently
    /// stalled adapter cannot head-of-line block reclamation of other retired adapters.
    @discardableResult
    internal func tryReclaimIfDrained(retainUntilReclaimed: AnyObject? = nil) -> Bool {
        guard let released = tryReclaimIfDrainedReturningReleased() else { return false }
        withExtendedLifetime(released) {}
        withExtendedLifetime(retainUntilReclaimed) {}
        return true
    }

    /// R2: Called ONLY on standalone fallback reclaim queue holding NO lock and NO other queue.
    /// Waits without deadline for drain thread and pull lease to finish, then clears pointers.
    internal func reclaimAfterDrain(retainUntilReclaimed: AnyObject? = nil) {
        drainRunner.waitUntilStopped()
        core.reclaimAfterDrain()
        let released = detachControlReferences()
        withExtendedLifetime(released) {}
        withExtendedLifetime(retainUntilReclaimed) {}
    }

    private func detachControlReferences() -> [AnyObject] {
        stateLock.withLockUnchecked { state in
            var objs: [AnyObject] = []
            if let d = state.delegate { objs.append(d) }
            if let b = state.getPlayoutBlock { objs.append(b as AnyObject) }
            if let a = state.boundAuthorization { objs.append(a) }
            state.delegate = nil
            state.getPlayoutBlock = nil
            state.boundAuthorization = nil
            state.initialized = false
            state.playoutInitialized = false
            state.playing = false
            return objs
        }
    }

    /// R1/R2/R3: Nonblocking retirement + handoff to router's single reclaimer queue.
    internal func retireAndDetach(retainUntilReclaimed: AnyObject? = nil) {
        retireAtomically()
        let owner = stateLock.withLock { state -> PlayoutRouter? in
            state.playing = false
            state.playoutInitialized = false
            state.initialized = false
            return state.router
        }
        if let owner {
            owner.retireAdapter(self, retainUntilReclaimed: retainUntilReclaimed)
        } else {
            let extraBox = RTUncheckedSendable(retainUntilReclaimed)
            Self.standaloneReclaimQueue.async { [self] in
                self.reclaimAfterDrain(retainUntilReclaimed: extraBox.value)
            }
        }
    }

    private func notifyOutputTransitionSynchronously(delegate: any LKRTCAudioDeviceDelegate) {
        let delegateBox = RTUncheckedSendable(delegate)
        delegate.dispatchSync { [weak self] in
            guard let self, !self.isRetired else { return }
            let ok = self.stateLock.withLock { $0.initialized && !self.core.isRetired }
            guard ok else { return }
            delegateBox.value.notifyAudioOutputInterrupted()
            delegateBox.value.notifyAudioOutputParametersChange()
            self.stateLock.withLock { state in
                state.interruptionNotificationCount += 1
                state.parameterNotificationCount += 1
            }
        }
    }

    // MARK: - Public observable API (unchanged)

    public var playoutPull: PlayoutPull { cachedPull }
    public var pulledCallbacks: Int64 { core.pulledCallbacksCounter.load() }
    public var pulledFrames: Int64 { core.pulledFramesCounter.load() }
    public var nonSilentCallbacks: Int64 { core.nonSilentCallbacksCounter.load() }
    public var drainTickCount: Int64 { drainRunner.tickCount }
    public var isDrainRunning: Bool { drainRunner.isRunning }

    public var notificationCounts: (interrupted: Int, parametersChanged: Int) {
        stateLock.withLock { ($0.interruptionNotificationCount, $0.parameterNotificationCount) }
    }

    @inline(__always)
    public func pullOnAudioThread(
        buffer: UnsafeMutablePointer<Int16>,
        frames: Int,
        format: PCMFormat
    ) {
        core.pullOnAudioThread(buffer: buffer, frames: frames, format: format)
    }

    public func detach() {
        retireAndDetach(retainUntilReclaimed: nil)
    }

    // MARK: - LKRTCAudioDevice conformance (ADM thread — R3: NEVER calls router synchronously)

    public var deviceInputSampleRate: Double { 48_000 }
    public var inputIOBufferDuration: TimeInterval { 0.01 }
    public var inputNumberOfChannels: Int { 1 }
    public var inputLatency: TimeInterval { 0 }

    public var deviceOutputSampleRate: Double { stateLock.withLock { $0.timing.format.sampleRate } }
    public var outputIOBufferDuration: TimeInterval { stateLock.withLock { $0.timing.ioBufferSeconds } }
    public var outputNumberOfChannels: Int { stateLock.withLock { $0.timing.format.channels } }
    public var outputLatency: TimeInterval { stateLock.withLock { $0.timing.latencySeconds } }

    public var isInitialized: Bool { stateLock.withLock { $0.initialized } }

    public func initialize(with delegate: any LKRTCAudioDeviceDelegate) -> Bool {
        guard !isRetired else { return false }
        drainRunner.requestStop()
        let timing = stateLock.withLockUnchecked { state -> StreamTiming in
            state.delegate = delegate
            state.getPlayoutBlock = delegate.getPlayoutData
            state.initialized = true
            return state.timing
        }
        _ = core.configureIfQuiescent(getPlayoutBlock: delegate.getPlayoutData, format: timing.format)
        return true
    }

    public func terminateDevice() -> Bool {
        // R1 + R3: Atomic retire + async handoff to router; NEVER enters router synchronously from ADM thread.
        retireAtomically()
        let owner = stateLock.withLock { state -> PlayoutRouter? in
            state.playing = false
            state.playoutInitialized = false
            state.initialized = false
            return state.router
        }
        if let owner {
            owner.retireAdapterAsync(self)
        } else {
            Self.standaloneReclaimQueue.async { [self] in
                self.reclaimAfterDrain(retainUntilReclaimed: nil)
            }
        }
        return true
    }

    // Strictly receive-only: never opens a microphone.
    public var isRecordingInitialized: Bool { false }
    public func initializeRecording() -> Bool { false }
    public var isRecording: Bool { false }
    public func startRecording() -> Bool { false }
    public func stopRecording() -> Bool { true }

    public var isPlayoutInitialized: Bool { stateLock.withLock { $0.playoutInitialized } }

    public func initializePlayout() -> Bool {
        stateLock.withLock { state in
            guard state.initialized, !core.isRetired else { return false }
            state.playoutInitialized = true
            return true
        }
    }

    public var isPlaying: Bool { stateLock.withLock { $0.playing } }

    public func startPlayout() -> Bool {
        guard !isRetired else { return false }
        let info = stateLock.withLockUnchecked { state -> (
            ok: Bool,
            delegate: (any LKRTCAudioDeviceDelegate)?,
            block: LKRTCAudioDeviceGetPlayoutDataBlock?,
            owner: PlayoutRouter?
        ) in
            guard state.initialized, !core.isRetired,
                  let delegate = state.delegate,
                  let block = state.getPlayoutBlock else {
                return (false, nil, nil, nil)
            }
            state.timing = Self.defaultTimerTiming
            return (true, delegate, block, state.router)
        }
        guard info.ok, let delegate = info.delegate else { return false }

        // Configure local drain BEFORE publishing `state.playing = true` so `transitionQueue`
        // cannot concurrently mutate `core` while `startPlayout()` initializes it.
        // If a prior drain tick is still exiting, `reconcile` retries via `onRunExited` (R4).
        let startedDrain: Bool
        if !drainRunner.isAlive && core.configureIfQuiescent(getPlayoutBlock: info.block, format: Self.defaultTimerTiming.format) {
            notifyOutputTransitionSynchronously(delegate: delegate)
            if !isRetired && !drainRunner.isAlive {
                core.lease.activate()
                if drainRunner.start() {
                    startedDrain = true
                } else {
                    core.lease.deactivate()
                    startedDrain = false
                }
            } else {
                startedDrain = false
            }
        } else {
            startedDrain = false
        }

        let publishedPlaying: Bool = stateLock.withLock { state in
            guard state.initialized, !core.isRetired else { return false }
            state.playing = true
            return true
        }
        if !publishedPlaying {
            drainRunner.requestStop()
            core.lease.deactivate()
            return false
        }
        info.owner?.scheduleReconcileAsync()
        return startedDrain || (!isRetired && isPlaying)
    }

    public func stopPlayout() -> Bool {
        let owner = stateLock.withLock { state -> PlayoutRouter? in
            state.playing = false
            state.playoutInitialized = false
            return state.router
        }
        deactivateDeviceMode()
        drainRunner.requestStop()
        owner?.scheduleReconcileAsync()
        return true
    }
}
