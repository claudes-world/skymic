// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicLinkRT
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

#if DEBUG
public struct PlayoutResourceCounters: Equatable, Sendable {
    public let installedBindings, maxInstalledBindings: Int
    public let activeRoutes, maxActiveRoutes: Int
    public let concurrentDevicePulls, maxConcurrentDevicePulls: Int
}

internal final class PlayoutResourceAccounting: @unchecked Sendable {
    static let shared = PlayoutResourceAccounting()
    private let lock = OSAllocatedUnfairLock<(bindings: Int, maxBindings: Int, routes: Int, maxRoutes: Int)>(initialState: (0, 0, 0, 0))
    private let concurrentPulls = CMicAtomicInt32(0), maxConcurrentPulls = CMicAtomicInt32(0)

    func bindingInstalled() { lock.withLock { $0.bindings += 1; if $0.bindings > $0.maxBindings { $0.maxBindings = $0.bindings } } }
    func bindingDetached() { lock.withLock { $0.bindings = max(0, $0.bindings - 1) } }
    func routeActivated() { lock.withLock { $0.routes += 1; if $0.routes > $0.maxRoutes { $0.maxRoutes = $0.routes } } }
    func routeDeactivated() { lock.withLock { $0.routes = max(0, $0.routes - 1) } }
    @inline(__always) func enterPull() {
        let n = concurrentPulls.addAndFetch(1)
        while true { let m = maxConcurrentPulls.load(); if n <= m || maxConcurrentPulls.compareExchange(expected: m, desired: n) { break } }
    }
    @inline(__always) func exitPull() { _ = concurrentPulls.addAndFetch(-1) }
    func snapshot() -> PlayoutResourceCounters {
        let cur = Int(max(0, concurrentPulls.load())), mx = Int(max(0, maxConcurrentPulls.load()))
        return lock.withLock { PlayoutResourceCounters(installedBindings: $0.bindings, maxInstalledBindings: $0.maxBindings, activeRoutes: $0.routes, maxActiveRoutes: $0.maxRoutes, concurrentDevicePulls: cur, maxConcurrentDevicePulls: mx) }
    }
    func resetHighWaterMarks() { maxConcurrentPulls.store(concurrentPulls.load()); lock.withLock { $0.maxBindings = $0.bindings; $0.maxRoutes = $0.routes } }
}
#endif

internal enum PlayoutWorkItem: Sendable {
    case allocate(requiresVerification: Bool, externalGate: Bool, reply: SyncReply<RouteConsumerHandle?>)
    case configureAuth(id: RouteConsumerID, requiresVerification: Bool, externalGate: Bool, cacheLifetimeNs: UInt64, reply: SyncReply<Bool>)
    case admInit(id: RouteConsumerID, delegate: SendableBox<any LKRTCAudioDeviceDelegate>, reply: SyncReply<Bool>)
    case admInitPlay(id: RouteConsumerID, reply: SyncReply<Bool>), admStartPlay(id: RouteConsumerID, reply: SyncReply<Bool>)
    case admStopPlay(id: RouteConsumerID, reply: SyncReply<Bool>), admTerminate(id: RouteConsumerID, nowNs: UInt64, reply: SyncReply<Bool>)
    case retire(id: RouteConsumerID, nowNs: UInt64, reply: SyncReply<Bool>?)
    case setGate(id: RouteConsumerID, open: Bool, seq: UInt64, suspendSeq: UInt64, nowNs: UInt64, reply: SyncReply<Bool>)
    case suspendAuth(id: RouteConsumerID, suspendSeq: UInt64, nowNs: UInt64, reply: SyncReply<(UInt64, UInt64)>?)
    case submitAuthEvidence(id: RouteConsumerID, epoch: UInt64, requestedAtNs: UInt64, ok: Bool, nowNs: UInt64, reply: SyncReply<AuthCommitResult>)
    case setWanted(RouteConsumerID?, reply: SyncReply<RouteResult>)
    case outputWillStop(installID: UInt64, reply: SyncReply<Bool>), outputWillStart(installID: UInt64, timing: StreamTiming, onDevice: Bool, reply: SyncReply<Bool>)
    case admNotified(id: RouteConsumerID, opID: UInt64), probe(SyncReply<Bool>), shutdown
}

internal final class PlayoutWorker: RouteWatchdogTarget, @unchecked Sendable {
    private static let tsFlags = AudioTimeStampFlags(rawValue: AudioTimeStampFlags.hostTimeValid.rawValue | AudioTimeStampFlags.sampleTimeValid.rawValue)

    private struct Runtime {
        let id: RouteConsumerID, handle: RouteConsumerHandle
        var delegate: (any LKRTCAudioDeviceDelegate)?, getPlayoutBlock: LKRTCAudioDeviceGetPlayoutDataBlock?
        var sampleTime: Int64 = 0, interruptCount = 0, paramCount = 0
    }

    let ringBox: PlayoutRingBox
    let watchdog: RouteWatchdog
    private let mailbox = RouteMailbox<PlayoutWorkItem>()
    private let shutdownFlag = CMicAtomicBool(false), progressCounter = CMicAtomicUInt64(0)
    #if DEBUG
    private let activeRouteFlag = CMicAtomicBool(false)
    #endif
    private let routedIDAtomic = CMicAtomicUInt64(0), deviceRunningAtomic = CMicAtomicBool(false)
    private let processClock: ProcessRunClock, pcmScratch: UnsafeMutablePointer<Int16>

    private var machine: PlayoutRouteMachine
    private var runtimes = Fixed2Slots<Runtime>(), mailboxScratch: [PlayoutWorkItem] = []
    private var clockLeased = false, lastTick: UInt64 = 0, currentInstallID: UInt64 = 0
    private var workerThread: RouteWorkerThread!

    #if DEBUG
    private let hasBeforeHook = CMicAtomicBool(false), beforeHookLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let hasBeforePushHook = CMicAtomicBool(false), beforePushHookLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    var testingHookBeforePull: (@Sendable () -> Void)? { get { beforeHookLock.withLock { $0 } } set { beforeHookLock.withLock { $0 = newValue }; hasBeforeHook.store(newValue != nil) } }
    var testingHookBeforePush: (@Sendable () -> Void)? { get { beforePushHookLock.withLock { $0 } } set { beforePushHookLock.withLock { $0 = newValue }; hasBeforePushHook.store(newValue != nil) } }
    var workerThreadIDForTesting: UInt64 { workerThread.threadID }
    #endif

    init(cacheLifetimeNs: UInt64, admWaitTicks: UInt64, admProbeTicks: UInt64, policy: RouteTimingPolicy, processClock: ProcessRunClock) {
        self.processClock = processClock; self.watchdog = RouteWatchdog(timingPolicy: policy)
        self.ringBox = PlayoutRingBox(sampleRate: 48_000, channels: 2)
        self.machine = PlayoutRouteMachine(outputTiming: PlayoutRouteMachine.defaultOutputTiming, deviceRunning: false, outputFormatVersion: 1, cacheLifetimeNs: cacheLifetimeNs, admWaitTicks: admWaitTicks, admProbeTicks: admProbeTicks)
        let scratch = UnsafeMutablePointer<Int16>.allocate(capacity: 4096 * 2); scratch.initialize(repeating: 0, count: 4096 * 2); self.pcmScratch = scratch
        self.mailboxScratch.reserveCapacity(16)
        let wd = self.watchdog, ringRef = self.ringBox
        self.workerThread = RouteWorkerThread.spawn(name: "MicLinkRTC.PlayoutWorker", simulateRefusal: policy.simulateRTSchedulingRefusal, onPolicyResult: { g, _ in wd.recordPolicyResult(g) }) { [weak self] in
            withExtendedLifetime(ringRef) { self?.runLoop() }
        }
    }

    deinit {
        #if DEBUG
        setRouteAccounting(false)
        #endif
        if clockLeased { processClock.release(); clockLeased = false }
        pcmScratch.deinitialize(count: 4096 * 2)
        pcmScratch.deallocate()
    }

    var ring: CMicPlayoutRingRef { ringBox.raw }
    var workerProgressCount: UInt64 { progressCounter.load() }
    var currentRoutedConsumerID: RouteConsumerID { routedIDAtomic.load() }
    var isDeviceRunning: Bool { deviceRunningAtomic.load() }

    #if DEBUG
    private func setRouteAccounting(_ active: Bool) {
        if active { if !activeRouteFlag.exchange(true) { PlayoutResourceAccounting.shared.routeActivated() } }
        else { if activeRouteFlag.exchange(false) { PlayoutResourceAccounting.shared.routeDeactivated() } }
    }
    #endif

    func enqueue(_ item: PlayoutWorkItem) { mailbox.enqueue(item); cmic_playout_ring_notify_mailbox(ring) }
    func enqueueProbe(_ reply: SyncReply<Bool>) { enqueue(.probe(reply)) }
    func shutdownAndJoin(timeoutNs: UInt64) {
        watchdog.markShutDown(); shutdownFlag.store(true); cmic_playout_ring_suspend(ring, 0); enqueue(.shutdown)
        _ = workerThread.joinBounded(timeoutNs: timeoutNs)
        #if DEBUG
        setRouteAccounting(false)
        #endif
    }

    @inline(__always) private func recordProgress() {
        _ = progressCounter.addAndFetch(1)
        if watchdog.isStalledAtomic.load() { watchdog.markRecoveredFromWorker() }
    }
    @inline(__always) private func runtimeSlot(for id: RouteConsumerID) -> Int? { runtimes.slot0?.id == id ? 0 : (runtimes.slot1?.id == id ? 1 : nil) }

    /// Production ring route reconciliation: writes active route strictly and idempotently from machine state.
    internal static func reconcileRing(
        machine: PlayoutRouteMachine,
        ring: CMicPlayoutRingRef,
        revokedRef: CMicAtomicBoolRef?,
        suspendSeqRef: CMicAtomicUInt64Ref?,
        nowNs: UInt64
    ) -> Bool {
        let desired = machine.desiredActiveRouteID
        guard desired != 0, let c = machine.consumer(id: desired) else {
            cmic_playout_ring_sync_route(ring, 0, nil, nil, 0, nowNs)
            return false
        }
        cmic_playout_ring_sync_route(ring, desired, revokedRef, suspendSeqRef, c.auth.appliedSuspendSeq, nowNs)
        return cmic_playout_ring_is_route_open(ring, desired)
    }

    private func syncRingRouteFromMachine(nowNs: UInt64) {
        let desired = machine.desiredActiveRouteID
        let rt: Runtime? = (desired != 0) ? runtimeSlot(for: desired).flatMap { runtimes[$0] } : nil
        let open = Self.reconcileRing(machine: machine, ring: ring, revokedRef: rt?.handle.revoked.rawRef, suspendSeqRef: rt?.handle.suspendSeq.rawRef, nowNs: nowNs)
        #if DEBUG
        setRouteAccounting(open)
        #else
        _ = open
        #endif
        routedIDAtomic.store(machine.activeRouted ?? 0)
        deviceRunningAtomic.store(machine.deviceRunning)
    }

    private func runLoop() {
        defer {
            #if DEBUG
            setRouteAccounting(false)
            #endif
            if clockLeased { processClock.release(); clockLeased = false }
        }
        var nextDiscardNs: UInt64 = 0
        drainMailbox()
        while !shutdownFlag.load() {
            if cmic_playout_ring_clear_mailbox_pending(ring) { drainMailbox(); if shutdownFlag.load() { break } }
            syncClockLease()
            if machine.hasPendingADMNotification {
                let tick = processClock.currentTick
                if tick != lastTick {
                    lastTick = tick; applyResult(machine.step(.processRunTick(nowTick: tick, nowNs: cmic_monotonic_now_ns()))); recordProgress()
                }
            }
            let nowNs = cmic_monotonic_now_ns()
            syncRingRouteFromMachine(nowNs: nowNs)
            let desired = machine.desiredActiveRouteID, hasPullable = machine.hasAnyPullableConsumer, lowWater = cmic_playout_ring_low_water(ring, nowNs)
            let caStalled = desired != 0 && cmic_playout_ring_is_ca_stalled(ring, nowNs)
            if caStalled && cmic_playout_ring_effective_available(ring) > 0 { _ = cmic_playout_ring_flush(ring) }

            if desired != 0 && !caStalled && cmic_playout_ring_is_route_open(ring, desired) {
                if cmic_playout_ring_effective_available(ring) < UInt64(lowWater) {
                    let pushedOk = runHotFrameTick(allowRingPush: true, nowNs: nowNs); recordProgress()
                    nextDiscardNs = cmic_monotonic_now_ns() &+ 10_000_000
                    if pushedOk { continue }
                    cmic_playout_ring_wait(ring, false, lowWater, 1_000_000); continue
                }
                recordProgress(); cmic_playout_ring_wait(ring, true, lowWater, 10_000_000)
            } else if hasPullable {
                if nextDiscardNs == 0 || nowNs >= nextDiscardNs {
                    _ = runHotFrameTick(allowRingPush: false, nowNs: nowNs); recordProgress()
                    let after = cmic_monotonic_now_ns(), cand = (nextDiscardNs == 0 ? after : nextDiscardNs) &+ 10_000_000
                    nextDiscardNs = (cand <= after) ? (after &+ 10_000_000) : cand; continue
                }
                recordProgress(); cmic_playout_ring_wait(ring, false, lowWater, min(nextDiscardNs - nowNs, 10_000_000))
            } else {
                nextDiscardNs = 0; recordProgress()
                cmic_playout_ring_wait(ring, false, lowWater, machine.hasPendingADMNotification ? 25_000_000 : 2_000_000_000)
            }
        }
    }

    private func syncClockLease() {
        let need = machine.hasPendingADMNotification
        if need && !clockLeased { processClock.acquire(); clockLeased = true; lastTick = processClock.currentTick }
        else if !need && clockLeased { processClock.release(); clockLeased = false }
    }

    private struct PrefillSnapshot { let slot, frames, ch: Int; let disc, pullStartNs: UInt64 }

    private func preparePrefill(for cand: PlayoutRouteMachine, res: PlayoutStepResult) -> PrefillSnapshot? {
        guard res.prefillPlayoutRing, cand.desiredActiveRouteID != 0, let s = runtimeSlot(for: cand.desiredActiveRouteID) else { return nil }
        let pullStartNs = cmic_monotonic_now_ns(), disc = cmic_playout_ring_discontinuity_epoch(ring)
        guard !cmic_playout_ring_is_ca_stalled(ring, pullStartNs), let pulled = pullIntoScratch(slot: s, timing: cand.outputTiming) else { return nil }
        return PrefillSnapshot(slot: s, frames: pulled.frames, ch: pulled.ch, disc: disc, pullStartNs: pullStartNs)
    }

    private func commitPrefillIfReady(_ prefill: PrefillSnapshot?, res: PlayoutStepResult) {
        guard let pf = prefill else { return }
        let expectedDisc = pf.disc &+ (res.flushPlayoutRing ? 1 : 0)
        _ = pushScratchToRing(slot: pf.slot, frames: pf.frames, ch: pf.ch, expectedDiscontinuity: expectedDisc, pullStartNs: pf.pullStartNs)
    }

    private func runCancellableBool(_ reply: SyncReply<Bool>, event: PlayoutRouteMachine.Event) {
        guard !reply.isCancelled else { return }
        var cand = machine
        let res = cand.step(event)
        let pf = preparePrefill(for: cand, res: res)
        _ = reply.commitIfPending(res.boolReply) { self.machine = cand; self.applyNonBlockingResult(res); self.commitPrefillIfReady(pf, res: res) }
    }

    private func drainMailbox() {
        mailbox.drain(into: &mailboxScratch)
        var idx = 0
        while idx < mailboxScratch.count {
            let item = mailboxScratch[idx]; idx &+= 1
            switch item {
            case let .allocate(reqVer, extGate, reply):
                guard !reply.isCancelled else { break }
                var cand = machine
                let res = cand.step(.allocate(requiresVerification: reqVer, externalGate: extGate))
                if let id = res.allocatedID, let s = cand.slotIndex(for: id) {
                    let h = RouteConsumerHandle(id: id, initialTiming: cand.outputTiming)
                    _ = reply.commitIfPending(h) { self.machine = cand; self.runtimes[s] = Runtime(id: id, handle: h); self.applyNonBlockingResult(res) }
                } else { _ = reply.commitIfPending(nil) }
            case let .configureAuth(id, reqVer, extGate, cacheNs, reply):
                runCancellableBool(reply, event: .configureAuth(id: id, requiresVerification: reqVer, externalGate: extGate, cacheLifetimeNs: cacheNs))
            case let .admInit(id, delBox, reply):
                guard !reply.isCancelled else { break }
                var cand = machine
                let res = cand.step(.admInit(id: id))
                _ = reply.commitIfPending(res.boolReply) {
                    self.machine = cand
                    if let s = self.runtimeSlot(for: id) {
                        if s == 0 { self.runtimes.slot0?.delegate = delBox.value; self.runtimes.slot0?.getPlayoutBlock = delBox.value.getPlayoutData }
                        else { self.runtimes.slot1?.delegate = delBox.value; self.runtimes.slot1?.getPlayoutBlock = delBox.value.getPlayoutData }
                    }
                    self.applyNonBlockingResult(res)
                }
            case let .admInitPlay(id, reply): runCancellableBool(reply, event: .admInitPlay(id: id))
            case let .admStartPlay(id, reply): runCancellableBool(reply, event: .admStartPlay(id: id, nowTick: processClock.currentTick))
            case let .admStopPlay(id, reply): applyResult(machine.step(.admStopPlay(id: id))); _ = reply.commitIfPending(true)
            case let .admTerminate(id, nowNs, reply): applyResult(machine.step(.admTerminate(id: id, nowNs: nowNs))); _ = reply.commitIfPending(true)
            case let .retire(id, nowNs, reply): applyResult(machine.step(.retire(id: id, nowNs: nowNs))); _ = reply?.commitIfPending(true)
            case let .setGate(id, open, seq, sSeq, nowNs, reply):
                if open { runCancellableBool(reply, event: .setGate(id: id, open: true, seq: seq, suspendSeq: sSeq, nowNs: nowNs)) }
                else { let res = machine.step(.setGate(id: id, open: false, seq: seq, suspendSeq: sSeq, nowNs: nowNs)); applyResult(res); _ = reply.commitIfPending(res.boolReply) }
            case let .suspendAuth(id, sSeq, nowNs, reply):
                applyResult(machine.step(.suspendAuth(id: id, suspendSeq: sSeq, nowNs: nowNs)))
                _ = reply?.commitIfPending(machine.consumer(id: id).map { ($0.auth.authEpoch, $0.auth.freshnessDeadlineNs) } ?? (0, UInt64.max))
            case let .submitAuthEvidence(id, ep, reqNs, ok, nowNs, reply):
                if ok {
                    guard !reply.isCancelled else { break }
                    var cand = machine
                    let res = cand.step(.submitAuthEvidence(id: id, epoch: ep, requestedAtNs: reqNs, ok: true, nowNs: nowNs))
                    let pf = preparePrefill(for: cand, res: res)
                    _ = reply.commitIfPending(res.authCommitReply) { self.machine = cand; self.applyNonBlockingResult(res); self.commitPrefillIfReady(pf, res: res) }
                } else {
                    let res = machine.step(.submitAuthEvidence(id: id, epoch: ep, requestedAtNs: reqNs, ok: false, nowNs: nowNs)); applyResult(res)
                    _ = reply.commitIfPending(res.authCommitReply)
                }
            case let .setWanted(target, reply):
                if target != nil {
                    guard !reply.isCancelled else { break }
                    var cand = machine
                    let res = cand.step(.setWanted(target))
                    let pf = (res.routeReply == .switched) ? preparePrefill(for: cand, res: res) : nil
                    _ = reply.commitIfPending(res.routeReply) { self.machine = cand; self.applyNonBlockingResult(res); self.commitPrefillIfReady(pf, res: res) }
                } else {
                    let res = machine.step(.setWanted(nil)); applyResult(res); _ = reply.commitIfPending(res.routeReply)
                }
            case let .outputWillStop(installID, reply):
                if installID != 0 && installID < currentInstallID { _ = reply.commitIfPending(true); break }
                if installID > currentInstallID { currentInstallID = installID }
                cmic_playout_ring_set_device_running(ring, false, cmic_monotonic_now_ns()); applyResult(machine.step(.outputWillStop)); _ = reply.commitIfPending(true)
            case let .outputWillStart(installID, timing, onDevice, reply):
                if installID != 0 && installID < currentInstallID { _ = reply.commitIfPending(true); break }
                if installID > currentInstallID { currentInstallID = installID }
                cmic_playout_ring_set_format(ring, UInt32(max(8_000, Int(timing.format.sampleRate.rounded()))), UInt32(max(1, min(2, timing.format.channels))))
                cmic_playout_ring_set_device_running(ring, onDevice, cmic_monotonic_now_ns())
                applyResult(machine.step(.outputWillStart(timing: timing, onDevice: onDevice, nowTick: processClock.currentTick))); _ = reply.commitIfPending(true)
            case let .admNotified(id, opID):
                if let s = runtimeSlot(for: id) { if s == 0 { runtimes.slot0?.interruptCount += 1; runtimes.slot0?.paramCount += 1 } else { runtimes.slot1?.interruptCount += 1; runtimes.slot1?.paramCount += 1 } }
                applyResult(machine.step(.admNotified(id: id, opID: opID)))
            case let .probe(reply): _ = reply.commitIfPending(true)
            case .shutdown:
                cmic_playout_ring_set_device_running(ring, false, cmic_monotonic_now_ns())
                applyResult(machine.step(.shutdown(nowNs: cmic_monotonic_now_ns())))
                shutdownFlag.store(true); mailboxScratch.removeAll(keepingCapacity: true); recordProgress(); return
            }
            syncRingRouteFromMachine(nowNs: cmic_monotonic_now_ns())
            recordProgress()
        }
        mailboxScratch.removeAll(keepingCapacity: true)
    }

    private func updateLeaf(id: RouteConsumerID) {
        guard id != 0, let s = runtimeSlot(for: id), let rt = runtimes[s], let c = machine.consumer(id: id) else { return }
        rt.handle.updateLeaf(timing: machine.outputTiming, initialized: c.initialized, ioInitialized: c.playoutInitialized, active: c.playing, auth: c.auth, readyForAudio: c.isDeviceEligible(formatVersion: machine.outputFormatVersion, shuttingDown: machine.shuttingDown), admReady: c.admSync == .ready(version: machine.outputFormatVersion), interrupts: rt.interruptCount, params: rt.paramCount)
    }

    private func releaseSlotResources(id: RouteConsumerID) {
        guard id != 0, let s = runtimeSlot(for: id), let rt = runtimes[s] else { return }
        runtimes[s] = nil
        var extra: [AnyObject] = []; if let d = rt.delegate { extra.append(d) }; if let b = rt.getPlayoutBlock { extra.append(b as AnyObject) }
        rt.handle.releaseOnUtilityQueue(extraObjects: extra)
    }

    private func applyNonBlockingResult(_ res: PlayoutStepResult) {
        if res.flushPlayoutRing { _ = cmic_playout_ring_flush(ring) }
        if res.leaf0 != 0 { updateLeaf(id: res.leaf0) }
        if res.leaf1 != 0 { updateLeaf(id: res.leaf1) }
        if let n = res.admNotify0 { dispatchADMAsync(id: n.id, opID: n.opID) }
        if let n = res.admNotify1 { dispatchADMAsync(id: n.id, opID: n.opID) }
        if res.unavailable0 != 0, let s = runtimeSlot(for: res.unavailable0) { runtimes[s]?.handle.notifyUnavailableAsync() }
        if res.unavailable1 != 0, let s = runtimeSlot(for: res.unavailable1) { runtimes[s]?.handle.notifyUnavailableAsync() }
        if res.release0 != 0 { releaseSlotResources(id: res.release0) }
        if res.release1 != 0 { releaseSlotResources(id: res.release1) }
        syncRingRouteFromMachine(nowNs: cmic_monotonic_now_ns())
    }

    private func applyResult(_ res: PlayoutStepResult) {
        applyNonBlockingResult(res)
        guard res.prefillPlayoutRing else { return }
        let nowNs = cmic_monotonic_now_ns(), active = machine.desiredActiveRouteID
        guard active != 0, let s = runtimeSlot(for: active), !cmic_playout_ring_is_ca_stalled(ring, nowNs) else { return }
        let lw = cmic_playout_ring_low_water(ring, nowNs)
        var chunks = 0
        while chunks < 4 && cmic_playout_ring_is_route_open(ring, active) && cmic_playout_ring_effective_available(ring) < UInt64(lw) {
            guard pullSlot(s, pushToRing: true) else { break }
            chunks += 1
        }
    }

    @discardableResult private func runHotFrameTick(allowRingPush: Bool, nowNs: UInt64) -> Bool {
        var revMask: UInt8 = 0, suspMask: UInt8 = 0
        if let rt = runtimes.slot0 {
            if rt.handle.revoked.load() { revMask |= 1 }
            else if let c = machine.slots.slot0, rt.handle.suspendSeq.load() != c.auth.appliedSuspendSeq { suspMask |= 1 }
        }
        if let rt = runtimes.slot1 {
            if rt.handle.revoked.load() { revMask |= 2 }
            else if let c = machine.slots.slot1, rt.handle.suspendSeq.load() != c.auth.appliedSuspendSeq { suspMask |= 2 }
        }
        let act = machine.stepFrameTick(revokedMask: revMask, suspendedMask: suspMask)
        if act.flushRing { _ = cmic_playout_ring_flush(ring) }
        syncRingRouteFromMachine(nowNs: nowNs)
        var ok = true
        if (act.pullToRingMask & 1) != 0 { ok = pullSlot(0, pushToRing: allowRingPush) && ok }
        else if (act.pullToDiscardMask & 1) != 0 { _ = pullSlot(0, pushToRing: false) }
        if (act.pullToRingMask & 2) != 0 { ok = pullSlot(1, pushToRing: allowRingPush) && ok }
        else if (act.pullToDiscardMask & 2) != 0 { _ = pullSlot(1, pushToRing: false) }
        return ok
    }

    private func pullIntoScratch(slot: Int, timing: StreamTiming) -> (frames: Int, ch: Int)? {
        guard let rt = runtimes[slot], let getPlayout = rt.getPlayoutBlock, !rt.handle.revoked.load() else { return nil }
        let frames = max(1, Int((timing.format.sampleRate / 100.0).rounded())), ch = max(1, min(2, timing.format.channels))
        let bytes = frames &* ch &* MemoryLayout<Int16>.size
        guard bytes > 0, bytes <= Int(UInt32.max) else { return nil }
        #if DEBUG
        if hasBeforeHook.load() { beforeHookLock.withLock { $0 }?() }
        guard !rt.handle.revoked.load() else { return nil }
        #endif
        var flags = AudioUnitRenderActionFlags(), ts = AudioTimeStamp()
        ts.mHostTime = mach_absolute_time(); ts.mSampleTime = Double(rt.sampleTime); ts.mFlags = Self.tsFlags
        if slot == 0 { runtimes.slot0?.sampleTime &+= Int64(frames) } else { runtimes.slot1?.sampleTime &+= Int64(frames) }
        var bl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(bytes), mData: UnsafeMutableRawPointer(pcmScratch)))
        guard getPlayout(&flags, &ts, 0, UInt32(frames), &bl) == noErr else { return nil }
        _ = rt.handle.audioCallbacks.addAndFetch(1); _ = rt.handle.audioFrames.addAndFetch(Int64(frames))
        return (frames, ch)
    }

    @discardableResult private func pushScratchToRing(slot: Int, frames: Int, ch: Int, expectedDiscontinuity: UInt64, pullStartNs: UInt64) -> Bool {
        guard let rt = (slot == 0 ? runtimes.slot0 : runtimes.slot1), let c = (slot == 0 ? machine.slots.slot0 : machine.slots.slot1) else { return false }
        #if DEBUG
        if hasBeforePushHook.load() { beforePushHookLock.withLock { $0 }?() }
        #endif
        let pushed = cmic_playout_ring_push(ring, pcmScratch, UInt32(frames), UInt32(ch), rt.id, rt.handle.revoked.rawRef, rt.handle.suspendSeq.rawRef, c.auth.appliedSuspendSeq, expectedDiscontinuity, pullStartNs, cmic_monotonic_now_ns())
        if pushed {
            var i = 0; let n = frames &* ch
            while i < n { if pcmScratch[i] != 0 { _ = rt.handle.nonSilentCallbacks.addAndFetch(1); break }; i &+= 1 }
        }
        return pushed
    }

    @discardableResult private func pullSlot(_ slot: Int, pushToRing: Bool) -> Bool {
        let pullStartNs = cmic_monotonic_now_ns(), disc = cmic_playout_ring_discontinuity_epoch(ring)
        guard let pulled = pullIntoScratch(slot: slot, timing: machine.outputTiming) else { return false }
        if !pushToRing { if let rt = runtimes[slot] { _ = rt.handle.discardCallbacks.addAndFetch(1) }; return true }
        return pushScratchToRing(slot: slot, frames: pulled.frames, ch: pulled.ch, expectedDiscontinuity: disc, pullStartNs: pullStartNs)
    }

    private func dispatchADMAsync(id: RouteConsumerID, opID: UInt64) {
        guard let s = runtimeSlot(for: id), let rt = runtimes[s], let del = rt.delegate else { return }
        let delBox = SendableBox(del), handle = rt.handle
        del.dispatchAsync { [weak self] in
            guard let self, !self.shutdownFlag.load(), !handle.revoked.load() else { return }
            delBox.value.notifyAudioOutputInterrupted(); delBox.value.notifyAudioOutputParametersChange(); self.enqueue(.admNotified(id: id, opID: opID))
        }
    }
}

public final class PlayoutRouter: @unchecked Sendable {
    #if DEBUG
    public static func resourceCounters() -> PlayoutResourceCounters { PlayoutResourceAccounting.shared.snapshot() }
    public static func resetResourceHighWaterMarks() { PlayoutResourceAccounting.shared.resetHighWaterMarks() }
    #endif

    private struct OutputBinding: @unchecked Sendable { var output: (any LoopbackOutput)?; var dispatch: BindingDispatchBox?; var generation: UInt64 = 0 }
    private struct WeakBox: @unchecked Sendable { weak var adapter: PlayoutDeviceAdapter? }

    private let setOutputLock = NSLock()
    private let outputInstallEpoch = CMicAtomicUInt64(0)
    private let outputLock = OSAllocatedUnfairLock<OutputBinding>(initialState: OutputBinding())
    private let adaptersLock = OSAllocatedUnfairLock<[RouteConsumerID: WeakBox]>(initialState: [:])
    internal let worker: PlayoutWorker

    #if DEBUG
    private let debugInstallLock = OSAllocatedUnfairLock<(@Sendable (PlayoutDeviceAdapter?, UInt64) -> Void)?>(initialState: nil)
    public var debugOnPullInstalled: (@Sendable (_ adapter: PlayoutDeviceAdapter?, _ installedHostNs: UInt64) -> Void)? { get { debugInstallLock.withLock { $0 } } set { debugInstallLock.withLock { $0 = newValue } } }
    public var debugCallerTimeoutCount: Int64 { worker.watchdog.callerTimeoutCount }
    public var debugWorkerProgressCount: UInt64 { worker.workerProgressCount }
    public var debugIsOutputAttached: Bool { outputLock.withLockUnchecked { $0.output != nil } }
    public var debugRoutedConsumerID: RouteConsumerID { worker.currentRoutedConsumerID }
    public var debugRoutedVerified: Bool { routedAdapter?.isBoundaryVerified ?? false }
    public var debugRoutedAuthorized: Bool { routedAdapter?.isAudioAuthorized ?? false }
    public var debugPlayoutLastPopNs: UInt64 { cmic_playout_ring_last_pop_ns(worker.ring) }
    internal var testingHookBeforePull: (@Sendable () -> Void)? { get { worker.testingHookBeforePull } set { worker.testingHookBeforePull = newValue } }
    internal var testingHookBeforePush: (@Sendable () -> Void)? { get { worker.testingHookBeforePush } set { worker.testingHookBeforePush = newValue } }
    internal var workerThreadIDForTesting: UInt64 { worker.workerThreadIDForTesting }
    #endif

    public convenience init(output: (any LoopbackOutput)? = nil) { self.init(output: output, cacheLifetimeNs: CaptureRouteMachine.defaultCacheLifetimeNs) }
    internal init(output: (any LoopbackOutput)? = nil, cacheLifetimeNs: UInt64, admWaitTicks: UInt64 = CaptureRouteMachine.defaultAdmWaitTicks, admProbeTicks: UInt64 = CaptureRouteMachine.defaultAdmProbeTicks, timingPolicy: RouteTimingPolicy = .production, processClock: ProcessRunClock = .shared) {
        self.worker = PlayoutWorker(cacheLifetimeNs: cacheLifetimeNs, admWaitTicks: admWaitTicks, admProbeTicks: admProbeTicks, policy: timingPolicy, processClock: processClock)
        if let output { setOutput(output) }
    }

    deinit {
        let old = outputLock.withLockUnchecked { b -> OutputBinding in let e = b; b = OutputBinding(); return e }
        #if DEBUG
        if old.dispatch != nil { PlayoutResourceAccounting.shared.bindingDetached() }
        #endif
        old.dispatch?.deactivate()
        let workerRef = worker
        if let oldOut = old.output {
            let box = SendableBox(oldOut), gen = old.generation, disp = old.dispatch
            RouteUtilityQueues.releaseQueue.async {
                PhysicalBindingRegistry.shared.detachIfCurrent(on: box.value, generation: gen) { box.value.onStreamEvent = nil; box.value.replacePull(nil) }
                disp?.deactivateAndQuiesce()
                workerRef.shutdownAndJoin(timeoutNs: 500_000_000)
                withExtendedLifetime(disp) {}
            }
        } else { workerRef.shutdownAndJoin(timeoutNs: 500_000_000) }
    }

    public var healthState: RouteHealthState { worker.watchdog.healthState }
    public var restartNoticeText: String? { worker.watchdog.restartNoticeText }
    public var requiresAppRestart: Bool { worker.watchdog.requiresAppRestart }
    public var onHealthStateChanged: (@Sendable (RouteHealthState) -> Void)? { get { worker.watchdog.onHealthStateChanged } set { worker.watchdog.onHealthStateChanged = newValue } }
    public var rtSchedulingGrantedCount: Int64 { worker.watchdog.rtSchedulingGrantedCount }
    public var rtSchedulingRefusalCount: Int64 { worker.watchdog.rtSchedulingRefusalCount }
    public var isOutputRunning: Bool { worker.isDeviceRunning }
    public var underrunCount: UInt64 { cmic_playout_ring_underrun_count(worker.ring) }
    public var routedAdapter: PlayoutDeviceAdapter? { let rid = worker.currentRoutedConsumerID; return rid == 0 ? nil : adaptersLock.withLock { $0[rid]?.adapter } }

    public func makeAdapter() -> PlayoutDeviceAdapter? { makeAdapter(requiresVerification: false, externalGate: true) }

    internal func makeAdapter(requiresVerification: Bool, externalGate: Bool) -> PlayoutDeviceAdapter? {
        guard let maybeHandle = callSync({ worker.enqueue(.allocate(requiresVerification: requiresVerification, externalGate: externalGate, reply: $0)) }), let handle = maybeHandle else { return nil }
        let adapter = PlayoutDeviceAdapter(router: self, worker: worker, handle: handle)
        adaptersLock.withLock { $0[handle.id] = WeakBox(adapter: adapter) }
        return adapter
    }
    public func unregister(_ adapter: PlayoutDeviceAdapter) { _ = adapter.retireAndDetach(retainUntilReleased: nil) }

    public func setOutput(_ newOutput: (any LoopbackOutput)?) {
        setOutputLock.lock()
        defer { setOutputLock.unlock() }
        let installID = outputInstallEpoch.addAndFetch(1)
        let old = outputLock.withLockUnchecked { b -> OutputBinding in let e = b; b = OutputBinding(); return e }
        #if DEBUG
        if old.dispatch != nil { PlayoutResourceAccounting.shared.bindingDetached() }
        #endif
        old.dispatch?.deactivateAndQuiesce()
        _ = callSync { worker.enqueue(.outputWillStop(installID: installID, reply: $0)) }
        let sameOutput = (old.output != nil && newOutput != nil && old.output === newOutput)
        if !sameOutput, let oldOut = old.output {
            let box = SendableBox(oldOut), oldGen = old.generation, oldDisp = old.dispatch
            RouteUtilityQueues.releaseQueue.async {
                PhysicalBindingRegistry.shared.detachIfCurrent(on: box.value, generation: oldGen) { box.value.onStreamEvent = nil; box.value.replacePull(nil) }
                withExtendedLifetime(oldDisp) {}
            }
        }
        guard let newOutput else { return }
        let newDisp = BindingDispatchBox(rawRing: UnsafeMutableRawPointer(worker.ring), ringOwner: worker.ringBox)
        let gen = PhysicalBindingRegistry.shared.install(on: newOutput) {
            newOutput.onStreamEvent = { [weak self] event in self?.handleOutputStreamEvent(event, installID: installID) }
            newOutput.replacePull { samples, frames, format in
                guard frames > 0, format.channels > 0 else { return }
                if let raw = cmic_binding_dispatch_enter(newDisp.raw) {
                    let r = OpaquePointer(raw)
                    #if DEBUG
                    if cmic_playout_ring_active_route(r) != 0 {
                        PlayoutResourceAccounting.shared.enterPull()
                        _ = cmic_playout_ring_pop(r, samples, UInt32(frames), UInt32(max(0, Int(format.sampleRate.rounded()))), UInt32(format.channels), cmic_monotonic_now_ns())
                        PlayoutResourceAccounting.shared.exitPull()
                    } else {
                        _ = cmic_playout_ring_pop(r, samples, UInt32(frames), UInt32(max(0, Int(format.sampleRate.rounded()))), UInt32(format.channels), cmic_monotonic_now_ns())
                    }
                    #else
                    _ = cmic_playout_ring_pop(r, samples, UInt32(frames), UInt32(max(0, Int(format.sampleRate.rounded()))), UInt32(format.channels), cmic_monotonic_now_ns())
                    #endif
                    cmic_binding_dispatch_exit(newDisp.raw)
                } else { memset(samples, 0, frames &* format.channels &* MemoryLayout<Int16>.size) }
            }
        }
        outputLock.withLockUnchecked { $0 = OutputBinding(output: newOutput, dispatch: newDisp, generation: gen) }
        #if DEBUG
        PlayoutResourceAccounting.shared.bindingInstalled()
        #endif
        withExtendedLifetime(old.dispatch) {}
    }

    @discardableResult public func route(to adapter: PlayoutDeviceAdapter?) -> RouteResult {
        let res: RouteResult
        if let adapter {
            guard adapter.worker === worker, !adapter.isRevokedAtomically else { return .failed }
            res = callSync { worker.enqueue(.setWanted(adapter.consumerID, reply: $0)) } ?? .failed
        } else { res = callSync { worker.enqueue(.setWanted(nil, reply: $0)) } ?? .failed }
        #if DEBUG
        if res == .switched || res == .cleared { debugOnPullInstalled?(res == .switched ? adapter : nil, clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
        #endif
        return res
    }

    public func handleOutputStreamEvent(_ event: StreamEvent) { handleOutputStreamEvent(event, installID: 0) }

    internal func handleOutputStreamEvent(_ event: StreamEvent, installID: UInt64) {
        if installID != 0 && installID != outputInstallEpoch.load() { return }
        switch event {
        case .willStop: _ = callSync { worker.enqueue(.outputWillStop(installID: installID, reply: $0)) }
        case let .willStart(timing, onDevice): _ = callSync { worker.enqueue(.outputWillStart(installID: installID, timing: timing, onDevice: onDevice, reply: $0)) }
        }
    }

    internal func removeAdapterRegistration(_ id: RouteConsumerID, adapter: PlayoutDeviceAdapter) {
        adaptersLock.withLock { m in if m[id]?.adapter === adapter || m[id]?.adapter == nil { m.removeValue(forKey: id) } }
    }
    internal func callSync<R: Sendable>(_ enqueue: (SyncReply<R>) -> Void) -> R? { worker.watchdog.callSync(target: worker, enqueue) }
    internal func updateTimingPolicyForTesting(_ mutate: (inout RouteTimingPolicy) -> Void) { worker.watchdog.updateTimingPolicyForTesting(mutate) }
    internal var callerTimeoutCountForTesting: Int64 { worker.watchdog.callerTimeoutCount }
    internal var probeSurvivedCountForTesting: Int64 { worker.watchdog.probeSurvivedCount }
    internal var confirmedStallCountForTesting: Int64 { worker.watchdog.confirmedStallCount }
    internal var recoveryCountForTesting: Int64 { worker.watchdog.recoveryCount }
    internal var bufferedPlayoutFramesForTesting: UInt64 { cmic_playout_ring_effective_available(worker.ring) }
}
