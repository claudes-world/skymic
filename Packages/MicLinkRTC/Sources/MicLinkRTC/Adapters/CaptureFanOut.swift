// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicLinkRT
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

internal enum CaptureWorkItem: Sendable {
    case allocate(requiresVerification: Bool, externalGate: Bool, reply: SyncReply<RouteConsumerHandle?>)
    case configureAuth(id: RouteConsumerID, requiresVerification: Bool, externalGate: Bool, cacheLifetimeNs: UInt64, reply: SyncReply<Bool>)
    case admInit(id: RouteConsumerID, delegate: SendableBox<any LKRTCAudioDeviceDelegate>, reply: SyncReply<Bool>)
    case admInitRec(id: RouteConsumerID, reply: SyncReply<Bool>), admStartRec(id: RouteConsumerID, reply: SyncReply<Bool>)
    case admStopRec(id: RouteConsumerID, reply: SyncReply<Bool>), admTerminate(id: RouteConsumerID, nowNs: UInt64, reply: SyncReply<Bool>)
    case retire(id: RouteConsumerID, nowNs: UInt64, reply: SyncReply<Bool>?)
    case setGate(id: RouteConsumerID, open: Bool, seq: UInt64, suspendSeq: UInt64, nowNs: UInt64, reply: SyncReply<Bool>)
    case suspendAuth(id: RouteConsumerID, suspendSeq: UInt64, nowNs: UInt64, reply: SyncReply<(UInt64, UInt64)>?)
    case submitAuthEvidence(id: RouteConsumerID, epoch: UInt64, requestedAtNs: UInt64, ok: Bool, nowNs: UInt64, reply: SyncReply<AuthCommitResult>)
    case streamWillStop(reply: SyncReply<Bool>), streamWillStart(timing: StreamTiming, reply: SyncReply<Bool>)
    case admNotified(id: RouteConsumerID, opID: UInt64), probe(SyncReply<Bool>), shutdown
    #if DEBUG
    case debugHold(entered: DispatchSemaphore, release: DispatchSemaphore)
    #endif
}

internal final class CaptureWorker: RouteWatchdogTarget, @unchecked Sendable {
    private static let tsFlags = AudioTimeStampFlags(rawValue: AudioTimeStampFlags.hostTimeValid.rawValue | AudioTimeStampFlags.sampleTimeValid.rawValue)

    private struct Runtime {
        let id: RouteConsumerID, handle: RouteConsumerHandle
        var delegate: (any LKRTCAudioDeviceDelegate)?, deliverBlock: LKRTCAudioDeviceDeliverRecordedDataBlock?
        var sampleTime: Int64 = 0, interruptCount = 0, paramCount = 0
    }

    let ringBox: CaptureRingBox
    let watchdog: RouteWatchdog
    private let mailbox = RouteMailbox<CaptureWorkItem>()
    private let shutdownFlag = CMicAtomicBool(false), progressCounter = CMicAtomicUInt64(0), activeCountAtomic = CMicAtomicInt32(0)
    private let processClock: ProcessRunClock, pcmScratch: UnsafeMutablePointer<Int16>
    private let physicalLock: OSAllocatedUnfairLock<(timing: StreamTiming, active: Bool)>

    private var machine: CaptureRouteMachine
    private var runtimes = Fixed2Slots<Runtime>(), mailboxScratch: [CaptureWorkItem] = []
    private var clockLeased = false, lastTick: UInt64 = 0
    private var workerThread: RouteWorkerThread!

    #if DEBUG
    private let hasBeforeHook = CMicAtomicBool(false), beforeHookLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let hasHostTimeHook = CMicAtomicBool(false), hostTimeHookLock = OSAllocatedUnfairLock<(@Sendable (UInt64) -> Void)?>(initialState: nil)
    var testingHookBeforeDeliver: (@Sendable () -> Void)? { get { beforeHookLock.withLock { $0 } } set { beforeHookLock.withLock { $0 = newValue }; hasBeforeHook.store(newValue != nil) } }
    var testingOnDeliveredHostTime: (@Sendable (UInt64) -> Void)? { get { hostTimeHookLock.withLock { $0 } } set { hostTimeHookLock.withLock { $0 = newValue }; hasHostTimeHook.store(newValue != nil) } }
    var workerThreadIDForTesting: UInt64 { workerThread.threadID }
    #endif

    init(initialTiming: StreamTiming, initiallyActive: Bool, cacheLifetimeNs: UInt64, admWaitTicks: UInt64, admProbeTicks: UInt64, policy: RouteTimingPolicy, processClock: ProcessRunClock) {
        self.processClock = processClock; self.watchdog = RouteWatchdog(timingPolicy: policy)
        self.physicalLock = OSAllocatedUnfairLock(initialState: (initialTiming, initiallyActive))
        let sr = UInt32(max(8_000, Int(initialTiming.format.sampleRate.rounded()))), ch = UInt32(max(1, min(2, initialTiming.format.channels)))
        self.ringBox = CaptureRingBox(sampleRate: sr, channels: ch)
        self.machine = CaptureRouteMachine(timing: initialTiming, streamActive: initiallyActive, streamVersion: 1, cacheLifetimeNs: cacheLifetimeNs, admWaitTicks: admWaitTicks, admProbeTicks: admProbeTicks)
        let scratch = UnsafeMutablePointer<Int16>.allocate(capacity: 4096 * 2); scratch.initialize(repeating: 0, count: 4096 * 2); self.pcmScratch = scratch
        self.mailboxScratch.reserveCapacity(16)
        let wd = self.watchdog, ringRef = self.ringBox
        self.workerThread = RouteWorkerThread.spawn(name: "MicLinkRTC.CaptureWorker", simulateRefusal: policy.simulateRTSchedulingRefusal, onPolicyResult: { g, _ in wd.recordPolicyResult(g) }) { [weak self] in
            withExtendedLifetime(ringRef) { self?.runLoop() }
        }
    }

    deinit { if clockLeased { processClock.release(); clockLeased = false }; pcmScratch.deinitialize(count: 4096 * 2); pcmScratch.deallocate() }

    var ring: CMicCaptureRingRef { ringBox.raw }
    var workerProgressCount: UInt64 { progressCounter.load() }
    var activeConsumerCount: Int { Int(activeCountAtomic.load()) }
    var currentPhysical: (timing: StreamTiming, active: Bool) { physicalLock.withLock { $0 } }

    func enqueue(_ item: CaptureWorkItem) { mailbox.enqueue(item); cmic_capture_ring_notify_mailbox(ring) }
    func enqueueProbe(_ reply: SyncReply<Bool>) { enqueue(.probe(reply)) }
    func updatePhysical(active: Bool, timing: StreamTiming? = nil) { physicalLock.withLock { p in p.active = active; if let timing { p.timing = timing } } }
    func shutdownAndJoin(timeoutNs: UInt64) {
        watchdog.markShutDown(); shutdownFlag.store(true); cmic_capture_ring_set_accepting(ring, false); enqueue(.shutdown)
        _ = workerThread.joinBounded(timeoutNs: timeoutNs)
    }

    @inline(__always) private func recordProgress() {
        _ = progressCounter.addAndFetch(1)
        if watchdog.isStalledAtomic.load() { watchdog.markRecoveredFromWorker() }
    }
    @inline(__always) private func runtimeSlot(for id: RouteConsumerID) -> Int? { runtimes.slot0?.id == id ? 0 : (runtimes.slot1?.id == id ? 1 : nil) }

    private func runLoop() {
        defer { if clockLeased { processClock.release(); clockLeased = false } }
        drainMailbox()
        while !shutdownFlag.load() {
            if cmic_capture_ring_clear_mailbox_pending(ring) { drainMailbox(); if shutdownFlag.load() { break } }
            syncClockLease()
            if machine.hasPendingADMNotification {
                let tick = processClock.currentTick
                if tick != lastTick {
                    lastTick = tick
                    applyResult(machine.step(.processRunTick(nowTick: tick, nowNs: cmic_monotonic_now_ns(), reservePos: cmic_capture_ring_reserve_pos(ring), writePos: cmic_capture_ring_write_pos(ring)), nowHostTime: mach_absolute_time()))
                    recordProgress()
                }
            }
            if cmic_capture_ring_consume_overrun_pending(ring) {
                applyResult(machine.step(.overrun(reservePos: cmic_capture_ring_reserve_pos(ring), writePos: cmic_capture_ring_write_pos(ring)), nowHostTime: mach_absolute_time()))
                recordProgress(); continue
            }
            let frameCount = UInt32(max(1, Int((machine.timing.format.sampleRate / 100.0).rounded()))), channels = UInt32(max(1, min(2, machine.timing.format.channels)))
            if machine.captureAccepting {
                var startPos: UInt64 = 0, hostTime: UInt64 = 0, minEp: UInt64 = 0
                if cmic_capture_ring_pop(ring, pcmScratch, frameCount, channels, &startPos, &hostTime, &minEp) {
                    runHotFrameTick(startPos: startPos, frameCount: frameCount, channels: Int(channels), hostTime: hostTime, minAuthEpoch: minEp)
                    recordProgress(); continue
                }
            } else if cmic_capture_ring_available(ring) > 0 { cmic_capture_ring_discard_to(ring, cmic_capture_ring_write_pos(ring)) }
            if shutdownFlag.load() { break }
            recordProgress()
            let waitNs: UInt64 = machine.hasPendingADMNotification ? 25_000_000 : (machine.captureAccepting ? 50_000_000 : 2_000_000_000)
            cmic_capture_ring_wait(ring, machine.captureAccepting ? frameCount : 0, waitNs)
        }
    }

    private func runHotFrameTick(startPos: UInt64, frameCount: UInt32, channels: Int, hostTime: UInt64, minAuthEpoch: UInt64) {
        var revMask: UInt8 = 0, suspMask: UInt8 = 0
        if let rt = runtimes.slot0 {
            if rt.handle.revoked.load() { revMask |= 1 }
            else if let c = machine.slots.slot0, rt.handle.suspendSeq.load() != c.auth.appliedSuspendSeq { suspMask |= 1 }
        }
        if let rt = runtimes.slot1 {
            if rt.handle.revoked.load() { revMask |= 2 }
            else if let c = machine.slots.slot1, rt.handle.suspendSeq.load() != c.auth.appliedSuspendSeq { suspMask |= 2 }
        }
        let act = machine.stepFrameTick(frameStartPos: startPos, frameCount: UInt64(frameCount), frameHostTime: hostTime, frameMinAuthEpoch: minAuthEpoch, nowHostTime: mach_absolute_time(), reservePos: cmic_capture_ring_reserve_pos(ring), writePos: cmic_capture_ring_write_pos(ring), revokedMask: revMask, suspendedMask: suspMask)
        if act.bumpRingAuthEpoch { _ = cmic_capture_ring_bump_auth_epoch(ring) }
        if let acc = act.setCaptureAccepting { cmic_capture_ring_set_accepting(ring, acc) }
        if let disc = act.discardTo { cmic_capture_ring_discard_to(ring, disc) }
        if (act.deliverMask & 1) != 0 { deliverSlot(0, frameCount: Int(frameCount), channels: channels, hostTime: hostTime) }
        if (act.deliverMask & 2) != 0 { deliverSlot(1, frameCount: Int(frameCount), channels: channels, hostTime: hostTime) }
    }

    private func deliverSlot(_ slot: Int, frameCount: Int, channels: Int, hostTime: UInt64) {
        guard let rt = runtimes[slot], let c = machine.slots[slot], let deliver = rt.deliverBlock else { return }
        guard !rt.handle.revoked.load(), rt.handle.suspendSeq.load() == c.auth.appliedSuspendSeq else { return }
        let bytes = frameCount &* channels &* MemoryLayout<Int16>.size
        guard bytes > 0, bytes <= Int(UInt32.max) else { return }
        #if DEBUG
        if hasBeforeHook.load() { beforeHookLock.withLock { $0 }?() }
        guard !rt.handle.revoked.load(), rt.handle.suspendSeq.load() == c.auth.appliedSuspendSeq else { return }
        #endif
        var flags = AudioUnitRenderActionFlags(), ts = AudioTimeStamp()
        ts.mHostTime = hostTime; ts.mSampleTime = Double(rt.sampleTime); ts.mFlags = Self.tsFlags
        if slot == 0 { runtimes.slot0?.sampleTime &+= Int64(frameCount) } else { runtimes.slot1?.sampleTime &+= Int64(frameCount) }
        var bl = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(bytes), mData: UnsafeMutableRawPointer(pcmScratch)))
        _ = deliver(&flags, &ts, 0, UInt32(frameCount), &bl, nil, nil)
        #if DEBUG
        CaptureFanOut.recordDebugDeliveredMicHostNs()
        if hasHostTimeHook.load() { hostTimeHookLock.withLock { $0 }?(hostTime) }
        #endif
        _ = rt.handle.audioCallbacks.addAndFetch(1); _ = rt.handle.audioFrames.addAndFetch(Int64(frameCount))
    }

    private func syncClockLease() {
        let need = machine.hasPendingADMNotification
        if need && !clockLeased { processClock.acquire(); clockLeased = true; lastTick = processClock.currentTick }
        else if !need && clockLeased { processClock.release(); clockLeased = false }
    }

    private func runCancellableBool(_ reply: SyncReply<Bool>, event: CaptureRouteMachine.Event, nowHostTime: UInt64) {
        guard !reply.isCancelled else { return }
        var cand = machine
        let res = cand.step(event, nowHostTime: nowHostTime)
        _ = reply.commitIfPending(res.boolReply) { self.machine = cand; self.applyResult(res) }
    }

    private func drainMailbox() {
        mailbox.drain(into: &mailboxScratch)
        var idx = 0
        while idx < mailboxScratch.count {
            let item = mailboxScratch[idx]; idx &+= 1
            let rp = cmic_capture_ring_reserve_pos(ring), wp = cmic_capture_ring_write_pos(ring), nowHT = mach_absolute_time()
            switch item {
            case let .allocate(reqVer, extGate, reply):
                guard !reply.isCancelled else { break }
                var cand = machine
                let res = cand.step(.allocate(requiresVerification: reqVer, externalGate: extGate, reservePos: rp, writePos: wp), nowHostTime: nowHT)
                if let id = res.allocatedID, let s = cand.slotIndex(for: id) {
                    let h = RouteConsumerHandle(id: id, initialTiming: cand.timing)
                    _ = reply.commitIfPending(h) { self.machine = cand; self.runtimes[s] = Runtime(id: id, handle: h); self.activeCountAtomic.store(Int32(self.runtimes.count)); self.applyResult(res) }
                } else { _ = reply.commitIfPending(nil) }
            case let .configureAuth(id, reqVer, extGate, cacheNs, reply):
                runCancellableBool(reply, event: .configureAuth(id: id, requiresVerification: reqVer, externalGate: extGate, cacheLifetimeNs: cacheNs, reservePos: rp, writePos: wp), nowHostTime: nowHT)
            case let .admInit(id, delBox, reply):
                guard !reply.isCancelled else { break }
                var cand = machine
                let res = cand.step(.admInit(id: id), nowHostTime: nowHT)
                _ = reply.commitIfPending(res.boolReply) {
                    self.machine = cand
                    if let s = self.runtimeSlot(for: id) {
                        if s == 0 { self.runtimes.slot0?.delegate = delBox.value; self.runtimes.slot0?.deliverBlock = delBox.value.deliverRecordedData }
                        else { self.runtimes.slot1?.delegate = delBox.value; self.runtimes.slot1?.deliverBlock = delBox.value.deliverRecordedData }
                    }
                    self.applyResult(res)
                }
            case let .admInitRec(id, reply): runCancellableBool(reply, event: .admInitRec(id: id), nowHostTime: nowHT)
            case let .admStartRec(id, reply): syncClockLease(); runCancellableBool(reply, event: .admStartRec(id: id, nowTick: processClock.currentTick, reservePos: rp, writePos: wp), nowHostTime: nowHT)
            case let .admStopRec(id, reply):
                applyResult(machine.step(.admStopRec(id: id, reservePos: rp, writePos: wp), nowHostTime: nowHT)); _ = reply.commitIfPending(true)
            case let .admTerminate(id, nowNs, reply):
                applyResult(machine.step(.admTerminate(id: id, nowNs: nowNs, reservePos: rp, writePos: wp), nowHostTime: nowHT)); _ = reply.commitIfPending(true)
            case let .retire(id, nowNs, reply):
                applyResult(machine.step(.retire(id: id, nowNs: nowNs, reservePos: rp, writePos: wp), nowHostTime: nowHT)); _ = reply?.commitIfPending(true)
            case let .setGate(id, open, seq, sSeq, nowNs, reply):
                if open { runCancellableBool(reply, event: .setGate(id: id, open: true, seq: seq, suspendSeq: sSeq, nowNs: nowNs, reservePos: rp, writePos: wp), nowHostTime: nowHT) }
                else {
                    let res = machine.step(.setGate(id: id, open: false, seq: seq, suspendSeq: sSeq, nowNs: nowNs, reservePos: rp, writePos: wp), nowHostTime: nowHT); applyResult(res)
                    _ = reply.commitIfPending(res.boolReply)
                }
            case let .suspendAuth(id, sSeq, nowNs, reply):
                applyResult(machine.step(.suspendAuth(id: id, suspendSeq: sSeq, nowNs: nowNs, reservePos: rp, writePos: wp), nowHostTime: nowHT))
                _ = reply?.commitIfPending(machine.consumer(id: id).map { ($0.auth.authEpoch, $0.auth.freshnessDeadlineNs) } ?? (0, UInt64.max))
            case let .submitAuthEvidence(id, ep, reqNs, ok, nowNs, reply):
                if ok {
                    guard !reply.isCancelled else { break }
                    var cand = machine
                    let res = cand.step(.submitAuthEvidence(id: id, epoch: ep, requestedAtNs: reqNs, ok: true, nowNs: nowNs, reservePos: rp, writePos: wp), nowHostTime: nowHT)
                    _ = reply.commitIfPending(res.authCommitReply) { self.machine = cand; self.applyResult(res) }
                } else {
                    let res = machine.step(.submitAuthEvidence(id: id, epoch: ep, requestedAtNs: reqNs, ok: false, nowNs: nowNs, reservePos: rp, writePos: wp), nowHostTime: nowHT); applyResult(res)
                    _ = reply.commitIfPending(res.authCommitReply)
                }
            case let .streamWillStop(reply): applyResult(machine.step(.streamWillStop(reservePos: rp, writePos: wp), nowHostTime: nowHT)); _ = reply.commitIfPending(true)
            case let .streamWillStart(timing, reply):
                cmic_capture_ring_set_format(ring, UInt32(max(8_000, Int(timing.format.sampleRate.rounded()))), UInt32(max(1, min(2, timing.format.channels))))
                applyResult(machine.step(.streamWillStart(timing: timing, nowTick: processClock.currentTick, reservePos: cmic_capture_ring_reserve_pos(ring), writePos: cmic_capture_ring_write_pos(ring)), nowHostTime: nowHT))
                _ = reply.commitIfPending(true)
            case let .admNotified(id, opID):
                if let s = runtimeSlot(for: id) { if s == 0 { runtimes.slot0?.interruptCount += 1; runtimes.slot0?.paramCount += 1 } else { runtimes.slot1?.interruptCount += 1; runtimes.slot1?.paramCount += 1 } }
                applyResult(machine.step(.admNotified(id: id, opID: opID, reservePos: rp, writePos: wp), nowHostTime: nowHT))
            case let .probe(reply): _ = reply.commitIfPending(true)
            #if DEBUG
            case let .debugHold(entered, release): entered.signal(); _ = release.wait(timeout: .now() + .seconds(10))
            #endif
            case .shutdown:
                applyResult(machine.step(.shutdown(nowNs: cmic_monotonic_now_ns(), reservePos: rp, writePos: wp), nowHostTime: nowHT))
                shutdownFlag.store(true); mailboxScratch.removeAll(keepingCapacity: true); recordProgress(); return
            }
            recordProgress()
        }
        mailboxScratch.removeAll(keepingCapacity: true)
    }

    private func updateLeaf(id: RouteConsumerID) {
        guard id != 0, let s = runtimeSlot(for: id), let rt = runtimes[s], let c = machine.consumer(id: id) else { return }
        rt.handle.updateLeaf(timing: machine.timing, initialized: c.initialized, ioInitialized: c.recordingInitialized, active: c.recording, auth: c.auth, readyForAudio: c.isDeliverable(streamActive: machine.streamActive, streamVersion: machine.streamVersion, shuttingDown: machine.shuttingDown), admReady: c.admSync == .ready(version: machine.streamVersion), interrupts: rt.interruptCount, params: rt.paramCount)
    }

    private func releaseSlotResources(id: RouteConsumerID) {
        guard id != 0, let s = runtimeSlot(for: id), let rt = runtimes[s] else { return }
        runtimes[s] = nil
        var extra: [AnyObject] = []; if let d = rt.delegate { extra.append(d) }; if let b = rt.deliverBlock { extra.append(b as AnyObject) }
        rt.handle.releaseOnUtilityQueue(extraObjects: extra)
        activeCountAtomic.store(Int32(runtimes.count))
    }

    private func applyResult(_ res: CaptureStepResult) {
        if res.bumpRingAuthEpoch { _ = cmic_capture_ring_bump_auth_epoch(ring) }
        if let acc = res.setCaptureAccepting { cmic_capture_ring_set_accepting(ring, acc) }
        if let pos = res.discardCaptureRingTo { cmic_capture_ring_discard_to(ring, pos) }
        if res.leaf0 != 0 { updateLeaf(id: res.leaf0) }
        if res.leaf1 != 0 { updateLeaf(id: res.leaf1) }
        if let n = res.admNotify0 { dispatchADMAsync(id: n.id, opID: n.opID) }
        if let n = res.admNotify1 { dispatchADMAsync(id: n.id, opID: n.opID) }
        if res.unavailable0 != 0, let s = runtimeSlot(for: res.unavailable0) { runtimes[s]?.handle.notifyUnavailableAsync() }
        if res.unavailable1 != 0, let s = runtimeSlot(for: res.unavailable1) { runtimes[s]?.handle.notifyUnavailableAsync() }
        if res.release0 != 0 { releaseSlotResources(id: res.release0) }
        if res.release1 != 0 { releaseSlotResources(id: res.release1) }
    }

    private func dispatchADMAsync(id: RouteConsumerID, opID: UInt64) {
        guard let s = runtimeSlot(for: id), let rt = runtimes[s], let del = rt.delegate else { return }
        let delBox = SendableBox(del), handle = rt.handle
        del.dispatchAsync { [weak self] in
            guard let self, !self.shutdownFlag.load(), !handle.revoked.load() else { return }
            delBox.value.notifyAudioInputInterrupted(); delBox.value.notifyAudioInputParametersChange(); self.enqueue(.admNotified(id: id, opID: opID))
        }
    }
}

public final class CaptureFanOut: @unchecked Sendable {
    public static let maxConsumers = 2
    private let stream: (any AudioCaptureStream)?, bindingDispatch: BindingDispatchBox
    private var streamGeneration: UInt64 = 0
    internal let worker: CaptureWorker

    #if DEBUG
    private static let debugLastDeliveredHostNsAtomic = CMicAtomicUInt64(0)
    internal static func recordDebugDeliveredMicHostNs() { debugLastDeliveredHostNsAtomic.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
    public static var debugLastDeliveredMicHostNs: UInt64? { let v = debugLastDeliveredHostNsAtomic.load(); return v > 0 ? v : nil }
    public static func resetDebugLastDeliveredMicHostNs() { debugLastDeliveredHostNsAtomic.store(0) }
    public var debugCallerTimeoutCount: Int64 { worker.watchdog.callerTimeoutCount }
    public var debugWorkerProgressCount: UInt64 { worker.workerProgressCount }
    public func debugSetCallerTimeoutNs(_ ns: UInt64) { worker.watchdog.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = ns } }
    public func debugBeginWorkerStall() -> (@Sendable () -> Void) {
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        worker.enqueue(.debugHold(entered: entered, release: release))
        _ = entered.wait(timeout: .now() + .seconds(15))
        let released = CMicAtomicBool(false)
        return { if !released.exchange(true) { release.signal() } }
    }
    internal var testingHookBeforeDeliver: (@Sendable () -> Void)? { get { worker.testingHookBeforeDeliver } set { worker.testingHookBeforeDeliver = newValue } }
    internal var testingOnDeliveredHostTime: (@Sendable (UInt64) -> Void)? { get { worker.testingOnDeliveredHostTime } set { worker.testingOnDeliveredHostTime = newValue } }
    internal var workerThreadIDForTesting: UInt64 { worker.workerThreadIDForTesting }
    #endif

    public convenience init(stream: any AudioCaptureStream, assumeStreamInitiallyActive: Bool? = nil) {
        self.init(stream: stream, initialTiming: stream.timing, initiallyActive: assumeStreamInitiallyActive ?? (stream.state == .running))
    }
    public convenience init(initialTiming: StreamTiming = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.01, latency: 0), initiallyActive: Bool = true) {
        self.init(stream: nil, initialTiming: initialTiming, initiallyActive: initiallyActive)
    }
    internal init(stream: (any AudioCaptureStream)? = nil, initialTiming: StreamTiming, initiallyActive: Bool, cacheLifetimeNs: UInt64 = CaptureRouteMachine.defaultCacheLifetimeNs, admWaitTicks: UInt64 = CaptureRouteMachine.defaultAdmWaitTicks, admProbeTicks: UInt64 = CaptureRouteMachine.defaultAdmProbeTicks, timingPolicy: RouteTimingPolicy = .production, processClock: ProcessRunClock = .shared) {
        self.stream = stream
        #if DEBUG
        _ = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        #endif
        let worker = CaptureWorker(initialTiming: initialTiming, initiallyActive: initiallyActive, cacheLifetimeNs: cacheLifetimeNs, admWaitTicks: admWaitTicks, admProbeTicks: admProbeTicks, policy: timingPolicy, processClock: processClock)
        self.worker = worker
        let disp = BindingDispatchBox(rawRing: UnsafeMutableRawPointer(worker.ring), ringOwner: worker.ringBox)
        self.bindingDispatch = disp
        if let stream {
            self.streamGeneration = PhysicalBindingRegistry.shared.install(on: stream) {
                stream.onStreamEvent = { [weak self] event in self?.handleStreamEvent(event) }
                stream.replaceSink { samples, frames, format, hostTime in
                    guard frames > 0, format.channels > 0 else { return }
                    if let raw = cmic_binding_dispatch_enter(disp.raw) {
                        cmic_capture_ring_push(OpaquePointer(raw), samples, UInt32(frames), UInt32(max(0, Int(format.sampleRate.rounded()))), UInt32(format.channels), hostTime)
                        cmic_binding_dispatch_exit(disp.raw)
                    }
                }
            }
        }
    }

    deinit {
        bindingDispatch.deactivate()
        let oldStream = stream, gen = streamGeneration, disp = bindingDispatch, workerRef = worker
        if let oldStream {
            let box = SendableBox(oldStream)
            RouteUtilityQueues.releaseQueue.async {
                PhysicalBindingRegistry.shared.detachIfCurrent(on: box.value, generation: gen) { box.value.onStreamEvent = nil; box.value.replaceSink(nil) }
                disp.deactivateAndQuiesce()
                workerRef.shutdownAndJoin(timeoutNs: 500_000_000)
                withExtendedLifetime(disp) {}
            }
        } else { workerRef.shutdownAndJoin(timeoutNs: 500_000_000) }
    }

    @inline(__always) public func deliver(samples: UnsafePointer<Int16>, frames: Int, format: PCMFormat, hostTime: UInt64) {
        guard frames > 0, format.channels > 0 else { return }
        if let raw = cmic_binding_dispatch_enter(bindingDispatch.raw) {
            cmic_capture_ring_push(OpaquePointer(raw), samples, UInt32(frames), UInt32(max(0, Int(format.sampleRate.rounded()))), UInt32(format.channels), hostTime)
            cmic_binding_dispatch_exit(bindingDispatch.raw)
        }
    }

    public var healthState: RouteHealthState { worker.watchdog.healthState }
    public var restartNoticeText: String? { worker.watchdog.restartNoticeText }
    public var requiresAppRestart: Bool { worker.watchdog.requiresAppRestart }
    public var onHealthStateChanged: (@Sendable (RouteHealthState) -> Void)? { get { worker.watchdog.onHealthStateChanged } set { worker.watchdog.onHealthStateChanged = newValue } }
    public var rtSchedulingGrantedCount: Int64 { worker.watchdog.rtSchedulingGrantedCount }
    public var rtSchedulingRefusalCount: Int64 { worker.watchdog.rtSchedulingRefusalCount }
    public var currentTiming: StreamTiming { worker.currentPhysical.timing }
    public var isStreamActive: Bool { worker.currentPhysical.active }
    public var attachedConsumerCount: Int { worker.activeConsumerCount }
    public var totalInputCallbacks: Int64 { Int64(cmic_capture_ring_total_callbacks(worker.ring)) }
    public var totalInputFrames: Int64 { Int64(cmic_capture_ring_total_frames(worker.ring)) }
    public var formatMismatchCallbacks: Int64 { Int64(cmic_capture_ring_format_mismatches(worker.ring)) }
    public var overrunCount: UInt64 { cmic_capture_ring_overrun_count(worker.ring) }

    public func makeAdapter() -> CaptureDeviceAdapter? { makeAdapter(requiresVerification: false, externalGate: false) }

    internal func makeAdapter(requiresVerification: Bool, externalGate: Bool) -> CaptureDeviceAdapter? {
        guard let maybeHandle = callSync({ worker.enqueue(.allocate(requiresVerification: requiresVerification, externalGate: externalGate, reply: $0)) }), let handle = maybeHandle else { return nil }
        return CaptureDeviceAdapter(fanOut: self, worker: worker, handle: handle)
    }

    public func handleStreamEvent(_ event: StreamEvent) {
        switch event {
        case .willStop: worker.updatePhysical(active: false); _ = callSync { worker.enqueue(.streamWillStop(reply: $0)) }
        case .willStart(let timing, onDevice: _): worker.updatePhysical(active: true, timing: timing); _ = callSync { worker.enqueue(.streamWillStart(timing: timing, reply: $0)) }
        }
    }

    internal func callSync<R: Sendable>(_ enqueue: (SyncReply<R>) -> Void) -> R? { worker.watchdog.callSync(target: worker, enqueue) }
    internal func updateTimingPolicyForTesting(_ mutate: (inout RouteTimingPolicy) -> Void) { worker.watchdog.updateTimingPolicyForTesting(mutate) }
    internal var callerTimeoutCountForTesting: Int64 { worker.watchdog.callerTimeoutCount }
    internal var probeSurvivedCountForTesting: Int64 { worker.watchdog.probeSurvivedCount }
    internal var confirmedStallCountForTesting: Int64 { worker.watchdog.confirmedStallCount }
    internal var recoveryCountForTesting: Int64 { worker.watchdog.recoveryCount }
}
