// SPDX-License-Identifier: MIT

import CMicLinkRT
import Darwin
import Foundation
import MicLinkCore
import os

// MARK: - Monotonic Statistics Collection Token & Shared Consumer State

public struct StatisticsCollectionToken: Equatable, Sendable {
    public let epoch: UInt64, requestedAtMonotonicNs: UInt64, freshnessDeadlineNs: UInt64
    public init(epoch: UInt64, requestedAtMonotonicNs: UInt64, freshnessDeadlineNs: UInt64) {
        self.epoch = epoch; self.requestedAtMonotonicNs = requestedAtMonotonicNs; self.freshnessDeadlineNs = freshnessDeadlineNs
    }
    public var isEligibleForFreshness: Bool { requestedAtMonotonicNs > freshnessDeadlineNs }
    public var remainingCacheWaitNs: UInt64 {
        requestedAtMonotonicNs > freshnessDeadlineNs ? 0 : ((freshnessDeadlineNs - requestedAtMonotonicNs) == UInt64.max ? UInt64.max : (freshnessDeadlineNs - requestedAtMonotonicNs + 1))
    }
}

internal protocol RouteAudioAuthorizing: AnyObject, Sendable {
    var consumerID: RouteConsumerID { get }
    var isRevokedAtomically: Bool { get }
    var isBoundaryVerified: Bool { get }
    var isAudioAuthorized: Bool { get }
    var currentAuthEpoch: UInt64 { get }
    var freshnessDeadlineNs: UInt64 { get }
    var isPermanentlyRevoked: Bool { get }
    @discardableResult func configureLinkAuthorization(requiresVerification: Bool, externalGate: Bool, cacheLifetimeNs: UInt64, onWorkerUnavailable: @escaping @Sendable () -> Void) -> Bool
    func beginStatisticsCollection(nowNs: UInt64) -> StatisticsCollectionToken
    func remainingFreshnessWaitNs(nowNs: UInt64) -> UInt64
    @discardableResult func setExternalGateSyncOutcome(_ open: Bool, nowNs: UInt64) -> Bool?
    @discardableResult func setExternalGateSync(_ open: Bool, nowNs: UInt64) -> Bool
    @discardableResult func requestSuspendAuthAsync(nowNs: UInt64) -> UInt64
    func completeSuspendAuthSync(suspendSeq: UInt64, nowNs: UInt64) -> (epoch: UInt64, freshnessDeadlineNs: UInt64)?
    func submitAuthEvidenceSync(collection: StatisticsCollectionToken, ok: Bool, nowNs: UInt64) -> AuthCommitResult
    func revokeAtomically()
    @discardableResult func retireAndDetach(retainUntilReleased: AnyObject?) -> Bool
}

internal struct RouteLeafSnapshot: Sendable {
    var timing: StreamTiming
    var initialized = false, ioInitialized = false, active = false
    var isVerified = false, isOpen = false, isReadyForAudio = false, isADMReady = false
    var authEpoch: UInt64 = 1, appliedSuspendSeq: UInt64 = 0, freshnessDeadlineNs: UInt64 = 0
    var permanentlyRevoked = false
    var interruptionNotifications = 0, parameterNotifications = 0
}

internal final class RouteConsumerHandle: @unchecked Sendable {
    struct Meta: @unchecked Sendable { var onWorkerUnavailable: (@Sendable () -> Void)?; var retainedObjects: [AnyObject] = []; var resourcesReleased = false }

    let id: RouteConsumerID
    let revoked = CMicAtomicBool(false), suspendSeq = CMicAtomicUInt64(0), gateSeq = CMicAtomicUInt64(0)
    let controlSeqLock = OSAllocatedUnfairLock<Void>(initialState: ())
    let audioCallbacks = CMicAtomicInt64(0), audioFrames = CMicAtomicInt64(0)
    let nonSilentCallbacks = CMicAtomicInt64(0), discardCallbacks = CMicAtomicInt64(0)
    let leafLock: OSAllocatedUnfairLock<RouteLeafSnapshot>
    let metaLock = OSAllocatedUnfairLock<Meta>(initialState: Meta())

    init(id: RouteConsumerID, initialTiming: StreamTiming) {
        self.id = id; self.leafLock = OSAllocatedUnfairLock(initialState: RouteLeafSnapshot(timing: initialTiming))
    }

    func updateLeaf(timing: StreamTiming, initialized: Bool, ioInitialized: Bool, active: Bool, auth: ConsumerAuthState, readyForAudio: Bool, admReady: Bool, interrupts: Int, params: Int) {
        leafLock.withLock { leaf in
            leaf.timing = timing; leaf.initialized = initialized; leaf.ioInitialized = ioInitialized; leaf.active = active
            leaf.isVerified = auth.isVerified; leaf.isOpen = auth.isOpen; leaf.isReadyForAudio = readyForAudio; leaf.isADMReady = admReady
            leaf.authEpoch = auth.authEpoch; leaf.appliedSuspendSeq = auth.appliedSuspendSeq; leaf.freshnessDeadlineNs = auth.freshnessDeadlineNs
            leaf.permanentlyRevoked = auth.permanentlyRevoked; leaf.interruptionNotifications = interrupts; leaf.parameterNotifications = params
        }
    }

    func retainUntilReleased(_ object: AnyObject) {
        let alreadyReleased = metaLock.withLockUnchecked { m -> Bool in
            if m.resourcesReleased { return true }
            m.retainedObjects.append(object)
            return false
        }
        if alreadyReleased { let b = SendableBox(object); RouteUtilityQueues.releaseQueue.async { withExtendedLifetime(b.value) {} } }
    }

    func releaseOnUtilityQueue(extraObjects: [AnyObject]) {
        revoked.store(true)
        leafLock.withLock { l in l.permanentlyRevoked = true; l.initialized = false; l.ioInitialized = false; l.active = false; l.isOpen = false; l.isVerified = false; l.isReadyForAudio = false; l.isADMReady = false }
        var objs = extraObjects
        objs.append(contentsOf: metaLock.withLockUnchecked { m -> [AnyObject] in m.resourcesReleased = true; let r = m.retainedObjects; m.retainedObjects = []; m.onWorkerUnavailable = nil; return r })
        if !objs.isEmpty { let b = SendableBox(objs); RouteUtilityQueues.releaseQueue.async { withExtendedLifetime(b.value) {} } }
    }

    func notifyUnavailableAsync() {
        let cb = metaLock.withLockUnchecked { m -> (@Sendable () -> Void)? in let f = m.onWorkerUnavailable; m.onWorkerUnavailable = nil; return f }
        if let cb { RouteUtilityQueues.failQueue.async(execute: cb) }
    }
}

// MARK: - Sequentially Consistent C11 Atomics & Lifetime Boxes

internal struct SendableBox<T>: @unchecked Sendable { let value: T; init(_ value: T) { self.value = value } }

internal final class CMicAtomicBool: @unchecked Sendable {
    let rawRef: CMicAtomicBoolRef
    init(_ initial: Bool = false) { self.rawRef = cmic_atomic_bool_create(initial) }
    deinit { cmic_atomic_bool_destroy(rawRef) }
    @inline(__always) func load() -> Bool { cmic_atomic_bool_load(rawRef) }
    @inline(__always) func store(_ v: Bool) { cmic_atomic_bool_store(rawRef, v) }
    @inline(__always) @discardableResult func exchange(_ v: Bool) -> Bool { cmic_atomic_bool_exchange(rawRef, v) }
}
internal final class CMicAtomicInt32: @unchecked Sendable {
    let rawRef: CMicAtomicInt32Ref
    init(_ initial: Int32 = 0) { self.rawRef = cmic_atomic_i32_create(initial) }
    deinit { cmic_atomic_i32_destroy(rawRef) }
    @inline(__always) func load() -> Int32 { cmic_atomic_i32_load(rawRef) }
    @inline(__always) func store(_ v: Int32) { cmic_atomic_i32_store(rawRef, v) }
    @inline(__always) @discardableResult func addAndFetch(_ d: Int32) -> Int32 { cmic_atomic_i32_add_fetch(rawRef, d) }
    @inline(__always) @discardableResult func compareExchange(expected: Int32, desired: Int32) -> Bool { cmic_atomic_i32_cas(rawRef, expected, desired) }
}
internal final class CMicAtomicInt64: @unchecked Sendable {
    let rawRef: CMicAtomicInt64Ref
    init(_ initial: Int64 = 0) { self.rawRef = cmic_atomic_i64_create(initial) }
    deinit { cmic_atomic_i64_destroy(rawRef) }
    @inline(__always) func load() -> Int64 { cmic_atomic_i64_load(rawRef) }
    @inline(__always) func store(_ v: Int64) { cmic_atomic_i64_store(rawRef, v) }
    @inline(__always) @discardableResult func addAndFetch(_ d: Int64) -> Int64 { cmic_atomic_i64_add_fetch(rawRef, d) }
    @inline(__always) @discardableResult func compareExchange(expected: Int64, desired: Int64) -> Bool { cmic_atomic_i64_cas(rawRef, expected, desired) }
}
internal final class CMicAtomicUInt64: @unchecked Sendable {
    let rawRef: CMicAtomicUInt64Ref
    init(_ initial: UInt64 = 0) { self.rawRef = cmic_atomic_u64_create(initial) }
    deinit { cmic_atomic_u64_destroy(rawRef) }
    @inline(__always) func load() -> UInt64 { cmic_atomic_u64_load(rawRef) }
    @inline(__always) func store(_ v: UInt64) { cmic_atomic_u64_store(rawRef, v) }
    @inline(__always) @discardableResult func addAndFetch(_ d: UInt64) -> UInt64 { cmic_atomic_u64_add_fetch(rawRef, d) }
    @inline(__always) @discardableResult func compareExchange(expected: UInt64, desired: UInt64) -> Bool { cmic_atomic_u64_cas(rawRef, expected, desired) }
}

internal final class CaptureRingBox: @unchecked Sendable {
    let raw: CMicCaptureRingRef
    init(sampleRate: UInt32, channels: UInt32) { self.raw = cmic_capture_ring_create(sampleRate, channels) }
    deinit { cmic_capture_ring_destroy(raw) }
}
internal final class PlayoutRingBox: @unchecked Sendable {
    let raw: CMicPlayoutRingRef
    init(sampleRate: UInt32, channels: UInt32) { self.raw = cmic_playout_ring_create(sampleRate, channels) }
    deinit { cmic_playout_ring_destroy(raw) }
}
internal final class BindingDispatchBox: @unchecked Sendable {
    let raw: CMicBindingDispatchRef
    private let ringOwner: AnyObject
    init(rawRing: UnsafeMutableRawPointer, ringOwner: AnyObject) { self.ringOwner = ringOwner; self.raw = cmic_binding_dispatch_create(rawRing) }
    func deactivate() { cmic_binding_dispatch_deactivate(raw) }
    func deactivateAndQuiesce() { cmic_binding_dispatch_deactivate_and_quiesce(raw) }
    deinit { cmic_binding_dispatch_deactivate(raw); cmic_binding_dispatch_destroy(raw); withExtendedLifetime(ringOwner) {} }
}

/// Per-object serialized generation guard preventing late detach from clearing a newer binding,
/// reclaiming unused entries after generation-safe final detach.
internal final class PhysicalBindingRegistry: @unchecked Sendable {
    static let shared = PhysicalBindingRegistry()
    private final class Entry: @unchecked Sendable { let lock = NSLock(); let currentGen = CMicAtomicUInt64(0); var activeCount: Int = 0 }
    private let mapLock = OSAllocatedUnfairLock<[ObjectIdentifier: Entry]>(initialState: [:])
    private let nextGen = CMicAtomicUInt64(0)

    #if DEBUG
    internal var entryCountForTesting: Int { mapLock.withLock { $0.count } }
    #endif

    private func releaseEntry(_ entry: Entry, for key: ObjectIdentifier) {
        mapLock.withLock { m in
            entry.activeCount -= 1
            if entry.activeCount == 0 && entry.currentGen.load() == 0 && m[key] === entry { m.removeValue(forKey: key) }
        }
    }
    func install(on obj: AnyObject, _ body: () -> Void) -> UInt64 {
        let key = ObjectIdentifier(obj)
        let e: Entry = mapLock.withLock { m in
            let entry = m[key] ?? { let n = Entry(); m[key] = n; return n }()
            entry.activeCount += 1; return entry
        }
        e.lock.lock()
        let g = nextGen.addAndFetch(1)
        e.currentGen.store(g); body()
        e.lock.unlock()
        releaseEntry(e, for: key)
        return g
    }
    func detachIfCurrent(on obj: AnyObject, generation: UInt64, _ body: () -> Void) {
        let key = ObjectIdentifier(obj)
        guard let e: Entry = mapLock.withLock({ m in guard let entry = m[key] else { return nil }; entry.activeCount += 1; return entry }) else { return }
        e.lock.lock()
        if e.currentGen.load() == generation { e.currentGen.store(0); body() }
        e.lock.unlock()
        releaseEntry(e, for: key)
    }
}

// MARK: - Utility Queues & Atomic 3-State SyncReply

internal enum RouteUtilityQueues {
    static let releaseQueue = DispatchQueue(label: "MicLinkRTC.Route.release", qos: .utility, attributes: .concurrent)
    static let failQueue = DispatchQueue(label: "MicLinkRTC.Route.fail", qos: .userInitiated)
    static let detachedTeardownQueue = DispatchQueue(label: "MicLinkRTC.Route.detachedTeardown", qos: .utility, attributes: .concurrent)
    static let probeQueue = DispatchQueue(label: "MicLinkRTC.Route.probe", qos: .userInitiated, attributes: .concurrent)
}

/// Synchronous reply with one atomic pending(0) / completed(1) / cancelled(2) state.
internal final class SyncReply<T: Sendable>: @unchecked Sendable {
    private let state = CMicAtomicInt32(0)
    private let valueLock = OSAllocatedUnfairLock<T?>(initialState: nil)
    private let sem = DispatchSemaphore(value: 0)

    var semaphore: DispatchSemaphore { sem }
    @inline(__always) var isCompleted: Bool { state.load() == 1 }
    @inline(__always) var isCancelled: Bool { state.load() == 2 }

    /// Atomically transitions pending(0) -> completed(1) and runs `applyBeforePublish` under mutual exclusion
    /// with cancellation so a cancelled opening never takes effect and a committed one is visible before wake-up.
    @discardableResult
    func commitIfPending(_ value: T, applyBeforePublish: () -> Void = {}) -> Bool {
        let won = valueLock.withLockUnchecked { slot -> Bool in
            guard state.compareExchange(expected: 0, desired: 1) else { return false }
            applyBeforePublish()
            slot = value
            return true
        }
        if won { sem.signal() }
        return won
    }

    func waitOrCancel(timeoutNs: UInt64) -> T? {
        if state.load() == 1 { return valueLock.withLock { $0 } }
        _ = sem.wait(timeout: .now() + .nanoseconds(Int(min(timeoutNs, UInt64(Int.max)))))
        return valueLock.withLock { slot -> T? in
            if state.load() == 1 { return slot }
            if state.compareExchange(expected: 0, desired: 2) { return nil }
            return slot
        }
    }
}

// MARK: - Process-Execution Step Clock (50 ms Steps Immune to SIGSTOP/Suspend/Sleep)

internal final class ProcessRunClock: @unchecked Sendable {
    static let shared = ProcessRunClock(stepDurationMs: 50)
    private let stepDurationMs: Int
    private let tickCounter = CMicAtomicUInt64(0)
    private var mutex = pthread_mutex_t(), cond = pthread_cond_t()
    private var activeUsers = 0, threadStarted = false, stopRequested = false
    #if DEBUG
    private var debugIsIdleWaiting = false
    var isIdleWaitingForTesting: Bool {
        pthread_mutex_lock(&mutex)
        let waiting = debugIsIdleWaiting
        pthread_mutex_unlock(&mutex)
        return waiting
    }
    #endif
    private var thread: pthread_t?

    init(stepDurationMs: Int = 50) {
        self.stepDurationMs = max(1, stepDurationMs)
        pthread_mutex_init(&mutex, nil); pthread_cond_init(&cond, nil)
    }
    deinit {
        pthread_mutex_lock(&mutex); stopRequested = true
        let started = threadStarted, tid = thread
        pthread_cond_broadcast(&cond); pthread_mutex_unlock(&mutex)
        if started, let tid { pthread_join(tid, nil) }
        pthread_cond_destroy(&cond); pthread_mutex_destroy(&mutex)
    }

    var currentTick: UInt64 { tickCounter.load() }

    func acquire() {
        pthread_mutex_lock(&mutex); activeUsers += 1
        if !threadStarted {
            threadStarted = true
            let raw = Unmanaged.passUnretained(self).toOpaque()
            var tid: pthread_t?
            if pthread_create(&tid, nil, { ptr in Unmanaged<ProcessRunClock>.fromOpaque(ptr).takeUnretainedValue().runLoop(); return nil }, raw) == 0 { thread = tid } else { threadStarted = false }
        }
        if activeUsers == 1 { pthread_cond_signal(&cond) }
        pthread_mutex_unlock(&mutex)
    }
    func release() { pthread_mutex_lock(&mutex); activeUsers = max(0, activeUsers - 1); pthread_mutex_unlock(&mutex) }

    private func runLoop() {
        let sec = stepDurationMs / 1000, nsec = (stepDurationMs % 1000) * 1_000_000
        while true {
            pthread_mutex_lock(&mutex)
            while activeUsers == 0 && !stopRequested {
                #if DEBUG
                debugIsIdleWaiting = true
                #endif
                pthread_cond_wait(&cond, &mutex)
            }
            #if DEBUG
            debugIsIdleWaiting = false
            #endif
            let done = stopRequested; pthread_mutex_unlock(&mutex)
            if done { return }
            var req = timespec(tv_sec: sec, tv_nsec: nsec), rem = timespec(tv_sec: 0, tv_nsec: 0)
            while nanosleep(&req, &rem) == -1 && errno == EINTR { req = rem }
            _ = tickCounter.addAndFetch(1)
        }
    }

    static func waitInProcessRunSteps(steps: Int, stepMs: Int, semaphore: DispatchSemaphore, isComplete: () -> Bool) -> Bool {
        guard steps > 0 else { return isComplete() }
        let stepNs = UInt64(max(1, stepMs)) * 1_000_000
        for _ in 0..<steps {
            if isComplete() || semaphore.wait(timeout: .now() + .nanoseconds(Int(stepNs))) == .success || isComplete() { return true }
        }
        return isComplete()
    }
}

// MARK: - RT Worker Thread & Mailbox

internal final class RouteWorkerThread: @unchecked Sendable {
    private var thread: pthread_t?
    private let exited = CMicAtomicBool(false), threadIDAtomic = CMicAtomicUInt64(0), exitSem = DispatchSemaphore(value: 0)
    private let joinedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    var threadID: UInt64 { threadIDAtomic.load() }

    static func spawn(name: String, periodMs: UInt32 = 10, computationMs: UInt32 = 2, constraintMs: UInt32 = 5, simulateRefusal: Bool = false, onPolicyResult: @escaping @Sendable (Bool, kern_return_t) -> Void, body: @escaping @Sendable () -> Void) -> RouteWorkerThread {
        let h = RouteWorkerThread()
        final class Ctx {
            let h: RouteWorkerThread; let name: String; let p, c, k: UInt32; let sim: Bool; let onPol: @Sendable (Bool, kern_return_t) -> Void; let body: @Sendable () -> Void
            init(_ h: RouteWorkerThread, _ n: String, _ p: UInt32, _ c: UInt32, _ k: UInt32, _ s: Bool, _ op: @escaping @Sendable (Bool, kern_return_t) -> Void, _ b: @escaping @Sendable () -> Void) { self.h = h; self.name = n; self.p = p; self.c = c; self.k = k; self.sim = s; self.onPol = op; self.body = b }
        }
        let raw = Unmanaged.passRetained(Ctx(h, name, periodMs, computationMs, constraintMs, simulateRefusal, onPolicyResult, body)).toOpaque()
        var tid: pthread_t?
        let rc = pthread_create(&tid, nil, { ptr in
            let ctx = Unmanaged<Ctx>.fromOpaque(ptr).takeRetainedValue()
            pthread_setname_np(ctx.name); ctx.h.threadIDAtomic.store(cmic_current_thread_id())
            var kr: kern_return_t = 0
            ctx.onPol(cmic_set_realtime_thread_policy(ctx.p, ctx.c, ctx.k, ctx.sim, &kr), kr)
            ctx.body(); ctx.h.exited.store(true); ctx.h.exitSem.signal(); return nil
        }, raw)
        precondition(rc == 0 && tid != nil, "pthread_create failed: \(rc)")
        var outTid: UInt64 = 0
        if let created = tid, pthread_threadid_np(created, &outTid) == 0, outTid != 0 {
            h.threadIDAtomic.store(outTid)
        }
        h.thread = tid; return h
    }

    @discardableResult func joinBounded(timeoutNs: UInt64) -> Bool {
        guard joinedLock.withLock({ a -> Bool in guard !a else { return false }; a = true; return true }), let tid = thread else { return exited.load() }
        if !exited.load() { _ = exitSem.wait(timeout: .now() + .nanoseconds(Int(min(timeoutNs, UInt64(Int.max))))) }
        if exited.load() { pthread_join(tid, nil); return true }
        pthread_detach(tid); return false
    }
}

internal final class RouteMailbox<Item: Sendable>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[Item]>(initialState: [])
    init() { lock.withLock { $0.reserveCapacity(16) } }
    func enqueue(_ item: Item) { lock.withLock { $0.append(item) } }
    func drain(into dst: inout [Item]) { dst.removeAll(keepingCapacity: true); lock.withLockUnchecked { src in if !src.isEmpty { swap(&src, &dst) } } }
}

// MARK: - Pure Watchdog (No Replacement, No Quarantine, Auto-Recovery)

internal protocol RouteWatchdogTarget: AnyObject, Sendable {
    var workerProgressCount: UInt64 { get }
    func enqueueProbe(_ reply: SyncReply<Bool>)
}

internal struct RouteTimingPolicy: Sendable {
    var callerWaitTimeoutNs: UInt64 = 1_000_000_000
    var probeStepMs: Int = 50
    var degradedProbeSteps: Int = 20     // 1.0 s process-run -> .degraded
    var restartTextSteps: Int = 200      // 10.0 s process-run -> .restartRecommended
    var simulateRTSchedulingRefusal: Bool = false
    static let production = RouteTimingPolicy()
}

internal final class RouteWatchdog: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var healthState: RouteHealthState = .healthy
        var probeActive = false, isShutDown = false
        var activeProbeSem: DispatchSemaphore? = nil
        var timingPolicy: RouteTimingPolicy
        var onHealthStateChanged: (@Sendable (RouteHealthState) -> Void)? = nil
        var rtGranted: Int64 = 0, rtRefused: Int64 = 0, callerTimeouts: Int64 = 0
        var probeSurvived: Int64 = 0, confirmedStalls: Int64 = 0, recoveries: Int64 = 0
    }

    private let lock: OSAllocatedUnfairLock<State>
    let isStalledAtomic = CMicAtomicBool(false)

    init(timingPolicy: RouteTimingPolicy = .production) { self.lock = OSAllocatedUnfairLock(initialState: State(timingPolicy: timingPolicy)) }

    var healthState: RouteHealthState { lock.withLock { $0.healthState } }
    var restartNoticeText: String? { healthState.restartText }
    var requiresAppRestart: Bool { healthState == .restartRecommended }
    var rtSchedulingGrantedCount: Int64 { lock.withLock { $0.rtGranted } }
    var rtSchedulingRefusalCount: Int64 { lock.withLock { $0.rtRefused } }
    var callerTimeoutCount: Int64 { lock.withLock { $0.callerTimeouts } }
    var probeSurvivedCount: Int64 { lock.withLock { $0.probeSurvived } }
    var confirmedStallCount: Int64 { lock.withLock { $0.confirmedStalls } }
    var recoveryCount: Int64 { lock.withLock { $0.recoveries } }
    var onHealthStateChanged: (@Sendable (RouteHealthState) -> Void)? {
        get { lock.withLockUnchecked { $0.onHealthStateChanged } }
        set { lock.withLockUnchecked { $0.onHealthStateChanged = newValue } }
    }

    func updateTimingPolicyForTesting(_ mutate: (inout RouteTimingPolicy) -> Void) { lock.withLockUnchecked { mutate(&$0.timingPolicy) } }
    func recordPolicyResult(_ granted: Bool) { lock.withLock { if granted { $0.rtGranted += 1 } else { $0.rtRefused += 1 } } }

    func callSync<Target: RouteWatchdogTarget, R: Sendable>(target: Target, _ enqueue: (SyncReply<R>) -> Void) -> R? {
        let (shutDown, timeoutNs) = lock.withLock { ($0.isShutDown, $0.timingPolicy.callerWaitTimeoutNs) }
        guard !shutDown else { return nil }
        let reply = SyncReply<R>()
        enqueue(reply)
        if let value = reply.waitOrCancel(timeoutNs: timeoutNs) { return value }
        let launch: (Int, Int, Int)? = lock.withLock { s in
            s.callerTimeouts += 1
            guard !s.isShutDown, !s.probeActive, s.healthState == .healthy else { return nil }
            s.probeActive = true
            return (s.timingPolicy.degradedProbeSteps, s.timingPolicy.restartTextSteps, s.timingPolicy.probeStepMs)
        }
        if let (dSteps, rSteps, stepMs) = launch {
            RouteUtilityQueues.probeQueue.async { [weak self, weak target] in
                guard let self, let target else { return }
                self.runProbe(target: target, degradedSteps: dSteps, restartSteps: rSteps, stepMs: stepMs)
            }
        }
        return nil
    }

    func markRecoveredFromWorker() {
        let cb: (@Sendable (RouteHealthState) -> Void)? = lock.withLockUnchecked { s in
            isStalledAtomic.store(false)
            guard s.healthState != .healthy else { return nil }
            s.healthState = .healthy; s.recoveries += 1; s.activeProbeSem?.signal()
            return s.onHealthStateChanged
        }
        if let cb { RouteUtilityQueues.failQueue.async { cb(.healthy) } }
    }

    func markShutDown() {
        lock.withLock { s in s.isShutDown = true; isStalledAtomic.store(false); s.activeProbeSem?.signal(); s.activeProbeSem = nil }
    }

    private func runProbe(target: any RouteWatchdogTarget, degradedSteps: Int, restartSteps: Int, stepMs: Int) {
        let startProgress = target.workerProgressCount
        let probeReply = SyncReply<Bool>()
        lock.withLock { $0.activeProbeSem = probeReply.semaphore }
        target.enqueueProbe(probeReply)

        let moved1 = ProcessRunClock.waitInProcessRunSteps(steps: degradedSteps, stepMs: stepMs, semaphore: probeReply.semaphore) {
            probeReply.isCompleted || target.workerProgressCount != startProgress || self.lock.withLock { $0.isShutDown }
        }
        let (enteredDegraded, cb1): (Bool, (@Sendable (RouteHealthState) -> Void)?) = lock.withLockUnchecked { s in
            if s.isShutDown { s.probeActive = false; s.activeProbeSem = nil; return (false, nil) }
            if moved1 || probeReply.isCompleted || target.workerProgressCount != startProgress {
                s.probeActive = false; s.activeProbeSem = nil; s.probeSurvived += 1; return (false, nil)
            }
            s.confirmedStalls += 1; s.healthState = .degraded; isStalledAtomic.store(true)
            return (true, s.onHealthStateChanged)
        }
        guard enteredDegraded else { return }
        if let cb1 { RouteUtilityQueues.failQueue.async { cb1(.degraded) } }

        let moved2 = ProcessRunClock.waitInProcessRunSteps(steps: max(1, restartSteps - degradedSteps), stepMs: stepMs, semaphore: probeReply.semaphore) {
            probeReply.isCompleted || target.workerProgressCount != startProgress || self.lock.withLock { $0.isShutDown || $0.healthState == .healthy }
        }
        let (nextState, cb2): (RouteHealthState?, (@Sendable (RouteHealthState) -> Void)?) = lock.withLockUnchecked { s in
            s.probeActive = false; s.activeProbeSem = nil
            if s.isShutDown { return (nil, nil) }
            if moved2 || probeReply.isCompleted || target.workerProgressCount != startProgress {
                guard s.healthState != .healthy else { return (nil, nil) }
                s.healthState = .healthy; s.recoveries += 1; isStalledAtomic.store(false)
                return (.healthy, s.onHealthStateChanged)
            }
            guard s.healthState == .degraded else { return (nil, nil) }
            s.healthState = .restartRecommended; isStalledAtomic.store(true)
            return (.restartRecommended, s.onHealthStateChanged)
        }
        if let nextState, let cb2 { RouteUtilityQueues.failQueue.async { cb2(nextState) } }
    }
}
