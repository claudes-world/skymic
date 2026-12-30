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
/// Honors all Mac output and `RTCAudioDevice.h` invariants:
/// - Always runs on ONE consistent OS thread per start/stop cycle (satisfies WebRTC's single-IO-thread requirement).
/// - Preallocates one fixed discard buffer at init (zero allocations per tick).
/// - Uses a per-run context with single stopping ownership, per-run wake semaphore, and per-run
///   `DispatchGroup` so concurrent `stopAndWait()` callers all release cleanly without deadlocking.
/// - Serializes `start()` against complete exit of any previous stopping run.
/// - Skips missed periods rather than bursting catch-up pulls.
final class PlayoutDrainRunner: @unchecked Sendable {
    private final class Run: @unchecked Sendable {
        let token: Int64
        let stopRequested = RTAtomicInt32(0)
        let wakeSemaphore = DispatchSemaphore(value: 0)
        let exitGroup = DispatchGroup()

        init(token: Int64) {
            self.token = token
            self.exitGroup.enter()
        }
    }

    private struct RunnerState {
        var activeRun: Run?
        var stoppingRun: Run?
        var nextToken: Int64 = 0
    }

    private enum StartAction {
        case alreadyRunning
        case waitForStopping(Run)
        case spawn(Run)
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
        stopAndWait()
        discardBuffer.deinitialize(count: discardBufferSampleCount)
        discardBuffer.deallocate()
    }

    var tickCount: Int64 { ticksCounter.load() }

    var isRunning: Bool {
        lock.withLock { $0.activeRun != nil }
    }

    /// Starts the drain thread if not already running, waiting for any prior stopping run to exit first.
    func start() {
        while true {
            let action: StartAction = lock.withLock { state in
                if state.activeRun != nil {
                    return .alreadyRunning
                }
                if let stopping = state.stoppingRun {
                    return .waitForStopping(stopping)
                }
                state.nextToken &+= 1
                let run = Run(token: state.nextToken)
                state.activeRun = run
                return .spawn(run)
            }

            switch action {
            case .alreadyRunning:
                return
            case .waitForStopping(let stopping):
                stopping.exitGroup.wait()
                lock.withLock { state in
                    if state.stoppingRun === stopping {
                        state.stoppingRun = nil
                    }
                }
            case .spawn(let run):
                let thread = Thread { [self] in
                    self.runLoop(run: run)
                }
                thread.name = "MicLinkRTC.PlayoutDrain"
                thread.qualityOfService = .userInteractive
                thread.start()
                return
            }
        }
    }

    /// Cancels the active drain loop (assigning a single stopping owner) and waits on the run's
    /// `DispatchGroup` until the drain thread has completely exited. Safe for concurrent callers.
    func stopAndWait() {
        let target: (run: Run, isStoppingOwner: Bool)? = lock.withLock { state in
            if let active = state.activeRun {
                state.activeRun = nil
                state.stoppingRun = active
                active.stopRequested.store(1)
                return (active, true)
            }
            if let stopping = state.stoppingRun {
                return (stopping, false)
            }
            return nil
        }
        guard let target else { return }
        if target.isStoppingOwner {
            target.run.wakeSemaphore.signal()
        }
        target.run.exitGroup.wait()
        lock.withLock { state in
            if state.stoppingRun === target.run {
                state.stoppingRun = nil
            }
        }
    }

    private func runLoop(run: Run) {
        #if DEBUG
        PlayoutResourceAccounting.shared.drainThreadStarted()
        #endif
        defer {
            #if DEBUG
            PlayoutResourceAccounting.shared.drainThreadExited()
            #endif
            lock.withLock { state in
                if state.activeRun === run { state.activeRun = nil }
                if state.stoppingRun === run { state.stoppingRun = nil }
            }
            run.exitGroup.leave()
        }

        let periodNs: UInt64 = 10_000_000 // 10 ms
        var nextDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ periodNs

        while run.stopRequested.load() == 0 {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs < nextDeadlineNs {
                let waitResult = run.wakeSemaphore.wait(timeout: DispatchTime(uptimeNanoseconds: nextDeadlineNs))
                if waitResult == .success || run.stopRequested.load() != 0 {
                    // Woken explicitly to stop.
                    break
                }
            }

            // Re-verify stop flag after wakeup (ignore stale ticks).
            guard run.stopRequested.load() == 0 else { break }

            // Pull one 10 ms block into preallocated discard buffer (zero allocation).
            pull(discardBuffer, framesPerTick, format)
            ticksCounter.addAndFetch(1)

            // Advance deadline; skip missed periods rather than catching up in a burst.
            let afterNs = DispatchTime.now().uptimeNanoseconds
            let candidate = nextDeadlineNs &+ periodNs
            if candidate <= afterNs {
                nextDeadlineNs = afterNs &+ periodNs
            } else {
                nextDeadlineNs = candidate
            }
        }
    }
}

/// Lock-free, allocation-free playout pull core captured by `PlayoutPull` and `PlayoutDrainRunner`.
/// Separated from `PlayoutDeviceAdapter` to avoid any retain cycle or `unowned` lifetime hazard.
final class PlayoutPullCore: @unchecked Sendable {
    private static let timestampFlags = AudioTimeStampFlags(
        rawValue: AudioTimeStampFlags.hostTimeValid.rawValue | AudioTimeStampFlags.sampleTimeValid.rawValue
    )

    let lease = RTQuiescableLease()
    let sampleTimeCounter = RTAtomicInt64(0)
    let pulledCallbacksCounter = RTAtomicInt64(0)
    let pulledFramesCounter = RTAtomicInt64(0)
    let nonSilentCallbacksCounter = RTAtomicInt64(0)
    let formatMismatchCallbacksCounter = RTAtomicInt64(0)

    // Mutated strictly while `lease` is inactive & quiescent (`inFlightCount == 0`).
    var getPlayoutBlock: LKRTCAudioDeviceGetPlayoutDataBlock?
    var linkAuthWordPointer: UnsafeMutablePointer<Int64>?
    var expectedSampleRate: Double = 48_000
    var expectedChannels: Int = 2

    func configureQuiescent(
        getPlayoutBlock: LKRTCAudioDeviceGetPlayoutDataBlock?,
        format: PCMFormat
    ) {
        lease.deactivateAndQuiesce()
        self.getPlayoutBlock = getPlayoutBlock
        self.expectedSampleRate = format.sampleRate
        self.expectedChannels = format.channels
    }

    func setLinkAuthWordPointerQuiescent(_ pointer: UnsafeMutablePointer<Int64>?) {
        lease.deactivateAndQuiesce()
        self.linkAuthWordPointer = pointer
    }

    func clearQuiescent() {
        lease.deactivateAndQuiesce()
        self.getPlayoutBlock = nil
    }

    /// Direct lock-free, allocation-free audio pull entry point (callable from IO thread or drain thread).
    /// When `enforceAuthorization` is `true` (device-output callback), reads the link's atomic
    /// authorization word BEFORE and AFTER calling `getPlayoutData`, and zeroes the entire buffer
    /// whenever authorization was closed or changed during the pull.
    /// When `enforceAuthorization` is `false` (discard timer), keeps pulling into the discard buffer.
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

        guard lease.tryEnter() else {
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

/// Isolated per-link receive-only `LKRTCAudioDevice` for the Mac receiver.
///
/// Guarantees:
/// - Receive-only (`initializeRecording` / `startRecording` always return `false`).
/// - Lock-free, allocation-free `PlayoutPull` closure safe on CoreAudio IO threads and drain timer thread.
/// - Never drives `getPlayoutData` from two threads simultaneously.
/// - Completes `notifyAudioOutputInterrupted` then `notifyAudioOutputParametersChange` on WebRTC's ADM
///   thread before enabling callbacks on every timer/device handoff or route switch.
/// - Synchronously quiesces all callbacks before returning from `stopPlayout()`, `terminateDevice()`,
///   or `detach()`.
public final class PlayoutDeviceAdapter: NSObject, LKRTCAudioDevice, @unchecked Sendable {
    public static let defaultTimerTiming = StreamTiming(
        PCMFormat(sampleRate: 48_000, channels: 2),
        buffer: 0.01,
        latency: 0
    )

    private struct State: @unchecked Sendable {
        var timing: StreamTiming
        var initialized: Bool = false
        var playoutInitialized: Bool = false
        var playing: Bool = false
        var detached: Bool = false
        var delegate: (any LKRTCAudioDeviceDelegate)?
        var getPlayoutBlock: LKRTCAudioDeviceGetPlayoutDataBlock?
        var boundAuthorization: LinkAudioAuthorization?
        var interruptionNotificationCount: Int = 0
        var parameterNotificationCount: Int = 0
    }

    private weak var router: PlayoutRouter?
    private let stateLock: OSAllocatedUnfairLock<State>
    private let driverQueue = DispatchQueue(label: "MicLinkRTC.PlayoutDeviceAdapter.driver")
    private let lifecycleGeneration = RTAtomicInt64(1)
    private let core = PlayoutPullCore()
    private let drainRunner: PlayoutDrainRunner
    private let cachedPull: PlayoutPull
    #if DEBUG
    private let deviceLeaseHeldLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    private func markDeviceLeaseActive(_ active: Bool) {
        let changed = deviceLeaseHeldLock.withLock { held -> Bool in
            guard held != active else { return false }
            held = active
            return true
        }
        guard changed else { return }
        if active {
            PlayoutResourceAccounting.shared.deviceLeaseActivated()
        } else {
            PlayoutResourceAccounting.shared.deviceLeaseDeactivated()
        }
    }
    #endif

    public init(
        router: PlayoutRouter? = nil,
        initialTiming: StreamTiming = PlayoutDeviceAdapter.defaultTimerTiming
    ) {
        self.router = router
        self.stateLock = OSAllocatedUnfairLock(initialState: State(timing: initialTiming))
        self.core.expectedSampleRate = initialTiming.format.sampleRate
        self.core.expectedChannels = initialTiming.format.channels

        let pullCore = self.core
        let devicePullBlock: PlayoutPull = { buffer, frames, format in
            pullCore.pullOnAudioThread(buffer: buffer, frames: frames, format: format, enforceAuthorization: true)
        }
        let discardPullBlock: PlayoutPull = { buffer, frames, format in
            pullCore.pullOnAudioThread(buffer: buffer, frames: frames, format: format, enforceAuthorization: false)
        }
        self.cachedPull = devicePullBlock
        self.drainRunner = PlayoutDrainRunner(
            format: Self.defaultTimerTiming.format,
            framesPerTick: 480,
            pull: discardPullBlock
        )
        super.init()
    }

    deinit {
        drainRunner.stopAndWait()
        core.clearQuiescent()
        #if DEBUG
        markDeviceLeaseActive(false)
        #endif
    }

    internal func bindRouter(_ router: PlayoutRouter) {
        self.router = router
    }

    /// Binds a receiver link's `LinkAudioAuthorization` onto the device-output pull callback.
    /// Retains `authorization` for the lifetime of this adapter so its atomic word stays valid.
    internal func bindLinkAuthorization(_ authorization: LinkAudioAuthorization) {
        stateLock.withLock { $0.boundAuthorization = authorization }
        driverQueue.sync {
            let wasActive = core.lease.isActive
            core.setLinkAuthWordPointerQuiescent(authorization.rawWordPointer)
            if wasActive {
                core.lease.activate()
            }
        }
    }

    /// Preallocated lock-free `PlayoutPull` closure installed on `LoopbackOutput` when this adapter is routed.
    public var playoutPull: PlayoutPull {
        cachedPull
    }

    public var pulledCallbacks: Int64 { core.pulledCallbacksCounter.load() }
    public var pulledFrames: Int64 { core.pulledFramesCounter.load() }
    public var nonSilentCallbacks: Int64 { core.nonSilentCallbacksCounter.load() }
    public var drainTickCount: Int64 { drainRunner.tickCount }
    public var isDrainRunning: Bool { drainRunner.isRunning }

    public var notificationCounts: (interrupted: Int, parametersChanged: Int) {
        stateLock.withLock { ($0.interruptionNotificationCount, $0.parameterNotificationCount) }
    }

    /// Direct lock-free, allocation-free audio pull entry point (callable from IO thread or drain thread).
    @inline(__always)
    public func pullOnAudioThread(
        buffer: UnsafeMutablePointer<Int16>,
        frames: Int,
        format: PCMFormat
    ) {
        core.pullOnAudioThread(buffer: buffer, frames: frames, format: format)
    }

    // MARK: - Router-coordinated driver transitions (non-RT)

    /// Stops any active drain timer and quiesces the pull lease so zero callbacks are in flight.
    internal func stopAndQuiesceCallbacks() {
        _ = lifecycleGeneration.addAndFetch(1)
        drainRunner.stopAndWait()
        core.lease.deactivateAndQuiesce()
        #if DEBUG
        markDeviceLeaseActive(false)
        #endif
        driverQueue.sync {
            drainRunner.stopAndWait()
            core.lease.deactivateAndQuiesce()
            #if DEBUG
            markDeviceLeaseActive(false)
            #endif
        }
    }

    /// Transitions this adapter into `.device` mode (caller installs `playoutPull` on `LoopbackOutput` right after).
    /// Returns `true` if this adapter is initialized and playing and ready for device callbacks.
    internal func prepareForDeviceCallbacks(timing: StreamTiming) -> Bool {
        // 1. Stop drain thread and quiesce old source first.
        stopAndQuiesceCallbacks()
        let transitionGen = lifecycleGeneration.load()

        let snapshot = stateLock.withLockUnchecked { state -> (playing: Bool, delegate: (any LKRTCAudioDeviceDelegate)?, block: LKRTCAudioDeviceGetPlayoutDataBlock?) in
            state.timing = timing
            guard !state.detached, state.initialized, state.playing else {
                return (false, nil, nil)
            }
            return (true, state.delegate, state.getPlayoutBlock)
        }

        driverQueue.sync {
            core.configureQuiescent(getPlayoutBlock: snapshot.block, format: timing.format)
        }

        guard snapshot.playing, let delegate = snapshot.delegate else {
            return false
        }

        // 2. Complete interruption then parameter change on WebRTC's ADM thread BEFORE enabling callbacks.
        notifyOutputTransitionSynchronously(delegate: delegate)

        // 3. Serialize activation on `driverQueue` against any concurrent stop/terminate/detach.
        return driverQueue.sync {
            guard lifecycleGeneration.load() == transitionGen else { return false }
            let stillPlaying = stateLock.withLock { !$0.detached && $0.initialized && $0.playing }
            guard stillPlaying else { return false }
            core.lease.activate()
            #if DEBUG
            markDeviceLeaseActive(true)
            #endif
            return true
        }
    }

    /// Transitions this adapter into `.drainTimer` mode so NetEq continues advancing at real-time rate.
    internal func transitionToDrainTimerIfPlaying() {
        stopAndQuiesceCallbacks()
        let transitionGen = lifecycleGeneration.load()

        let timing = Self.defaultTimerTiming
        let snapshot = stateLock.withLockUnchecked { state -> (playing: Bool, delegate: (any LKRTCAudioDeviceDelegate)?, block: LKRTCAudioDeviceGetPlayoutDataBlock?) in
            state.timing = timing
            guard !state.detached, state.initialized, state.playing else {
                return (false, nil, nil)
            }
            return (true, state.delegate, state.getPlayoutBlock)
        }

        driverQueue.sync {
            core.configureQuiescent(getPlayoutBlock: snapshot.block, format: timing.format)
        }

        guard snapshot.playing, let delegate = snapshot.delegate else { return }

        notifyOutputTransitionSynchronously(delegate: delegate)

        driverQueue.sync {
            guard lifecycleGeneration.load() == transitionGen else { return }
            let stillPlaying = stateLock.withLock { !$0.detached && $0.initialized && $0.playing }
            guard stillPlaying else { return }
            core.lease.activate()
            drainRunner.start()
        }
    }

    /// Detaches from router and quiesces all callbacks before closing/releasing `LKRTCPeerConnection`.
    public func detach() {
        _ = lifecycleGeneration.addAndFetch(1)
        let owner = stateLock.withLock { state -> PlayoutRouter? in
            state.detached = true
            return router
        }
        owner?.unregister(self)
        stopAndQuiesceCallbacks()
        driverQueue.sync {
            core.clearQuiescent()
        }
    }

    private func notifyOutputTransitionSynchronously(delegate: any LKRTCAudioDeviceDelegate) {
        let delegateBox = RTUncheckedSendable(delegate)
        delegate.dispatchSync { [weak self] in
            guard let self else { return }
            let ok = self.stateLock.withLock { $0.initialized && !$0.detached }
            guard ok else { return }
            delegateBox.value.notifyAudioOutputInterrupted()
            delegateBox.value.notifyAudioOutputParametersChange()
            self.stateLock.withLock { state in
                state.interruptionNotificationCount += 1
                state.parameterNotificationCount += 1
            }
        }
    }

    // MARK: - LKRTCAudioDevice conformance

    public var deviceInputSampleRate: Double { 48_000 }
    public var inputIOBufferDuration: TimeInterval { 0.01 }
    public var inputNumberOfChannels: Int { 1 }
    public var inputLatency: TimeInterval { 0 }

    public var deviceOutputSampleRate: Double {
        stateLock.withLock { $0.timing.format.sampleRate }
    }

    public var outputIOBufferDuration: TimeInterval {
        stateLock.withLock { $0.timing.ioBufferSeconds }
    }

    public var outputNumberOfChannels: Int {
        stateLock.withLock { $0.timing.format.channels }
    }

    public var outputLatency: TimeInterval {
        stateLock.withLock { $0.timing.latencySeconds }
    }

    public var isInitialized: Bool {
        stateLock.withLock { $0.initialized }
    }

    public func initialize(with delegate: any LKRTCAudioDeviceDelegate) -> Bool {
        stopAndQuiesceCallbacks()
        let timing = stateLock.withLockUnchecked { state -> StreamTiming in
            state.delegate = delegate
            state.getPlayoutBlock = delegate.getPlayoutData
            state.initialized = true
            return state.timing
        }
        driverQueue.sync {
            core.configureQuiescent(getPlayoutBlock: delegate.getPlayoutData, format: timing.format)
        }
        return true
    }

    public func terminateDevice() -> Bool {
        _ = lifecycleGeneration.addAndFetch(1)
        let owner: PlayoutRouter? = stateLock.withLock { state in
            state.playing = false
            state.playoutInitialized = false
            state.initialized = false
            state.delegate = nil
            state.getPlayoutBlock = nil
            return router
        }
        // Synchronously quiesce both drain thread and device IO callbacks before releasing WebRTC's block.
        stopAndQuiesceCallbacks()
        driverQueue.sync {
            core.clearQuiescent()
        }
        owner?.adapterDidStopPlayoutAsync(self)
        return true
    }

    // Strictly receive-only: never opens a microphone.
    public var isRecordingInitialized: Bool { false }
    public func initializeRecording() -> Bool { false }
    public var isRecording: Bool { false }
    public func startRecording() -> Bool { false }
    public func stopRecording() -> Bool { true }

    public var isPlayoutInitialized: Bool {
        stateLock.withLock { $0.playoutInitialized }
    }

    public func initializePlayout() -> Bool {
        stateLock.withLock { state in
            guard state.initialized else { return false }
            state.playoutInitialized = true
            return true
        }
    }

    public var isPlaying: Bool {
        stateLock.withLock { $0.playing }
    }

    public func startPlayout() -> Bool {
        let info = stateLock.withLockUnchecked { state -> (ok: Bool, delegate: (any LKRTCAudioDeviceDelegate)?, block: LKRTCAudioDeviceGetPlayoutDataBlock?, owner: PlayoutRouter?) in
            guard state.initialized, !state.detached, let delegate = state.delegate, let block = state.getPlayoutBlock else {
                return (false, nil, nil, nil)
            }
            state.playing = true
            return (true, delegate, block, router)
        }
        guard info.ok, let delegate = info.delegate else { return false }

        // Start in safe drain-timer mode immediately on ADM thread; if routed to a running LoopbackOutput,
        // the router asynchronously promotes this adapter to `.device` mode cleanly without lock inversion.
        stopAndQuiesceCallbacks()
        let startGen = lifecycleGeneration.load()
        let timerTiming = Self.defaultTimerTiming
        stateLock.withLock { $0.timing = timerTiming }
        driverQueue.sync {
            core.configureQuiescent(getPlayoutBlock: info.block, format: timerTiming.format)
        }

        notifyOutputTransitionSynchronously(delegate: delegate)

        let started: Bool = driverQueue.sync {
            guard lifecycleGeneration.load() == startGen else { return false }
            let stillPlaying = stateLock.withLock { !$0.detached && $0.initialized && $0.playing }
            guard stillPlaying else { return false }
            core.lease.activate()
            drainRunner.start()
            return true
        }
        if started {
            info.owner?.adapterDidStartPlayoutAsync(self)
        }
        return true
    }

    public func stopPlayout() -> Bool {
        _ = lifecycleGeneration.addAndFetch(1)
        let owner: PlayoutRouter? = stateLock.withLock { state in
            state.playing = false
            state.playoutInitialized = false
            return router
        }
        // Synchronously quiesce before returning to WebRTC.
        stopAndQuiesceCallbacks()
        owner?.adapterDidStopPlayoutAsync(self)
        return true
    }
}
