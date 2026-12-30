// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

// MARK: - Shared Pure Route Types

public typealias RouteConsumerID = UInt64

public enum RouteResult: Equatable, Sendable {
    case switched, cleared, failed
}

public enum RouteHealthState: Equatable, Sendable {
    case healthy, degraded, restartRecommended

    public var restartText: String? {
        self == .restartRecommended ? "Audio processing stalled for more than 10 seconds. Restart SkyMic if sound does not return." : nil
    }
}

internal enum AuthCommitResult: Equatable, Sendable {
    case authorized(newlyVerified: Bool, opened: Bool), staleEpoch, staleCache(remainingWaitNs: UInt64), permanentlyClosed
}

internal enum AdmSyncState: Equatable, Hashable, Sendable {
    case idle
    case notifying(opID: UInt64, startTick: UInt64, probed: Bool)
    case ready(version: UInt64)
}

internal extension UInt64 {
    @inline(__always) func saturatingAdd(_ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }
}

/// Fixed inline 2-slot storage eliminating dictionary/array heap allocations on RT workers.
internal struct Fixed2Slots<Element> {
    var slot0: Element? = nil
    var slot1: Element? = nil
    @inline(__always) var count: Int { (slot0 != nil ? 1 : 0) + (slot1 != nil ? 1 : 0) }
    @inline(__always) var isEmpty: Bool { slot0 == nil && slot1 == nil }
    @inline(__always) subscript(slot: Int) -> Element? {
        get { slot == 0 ? slot0 : slot1 }
        set { if slot == 0 { slot0 = newValue } else { slot1 = newValue } }
    }
    @inline(__always) func firstFreeSlot() -> Int? { slot0 == nil ? 0 : (slot1 == nil ? 1 : nil) }
}
extension Fixed2Slots: Equatable where Element: Equatable {}
extension Fixed2Slots: Sendable where Element: Sendable {}

internal struct ConsumerAuthState: Equatable, Hashable, Sendable {
    var externalGate: Bool
    var gateSeq: UInt64 = 0
    var authEpoch: UInt64 = 1
    var verifiedEpoch: UInt64 = 0
    var freshnessDeadlineNs: UInt64 = 0
    var permanentlyRevoked: Bool = false
    var appliedSuspendSeq: UInt64 = 0
    var requiresVerification: Bool
    var cacheLifetimeNs: UInt64

    init(requiresVerification: Bool, externalGate: Bool, cacheLifetimeNs: UInt64 = CaptureRouteMachine.defaultCacheLifetimeNs) {
        self.requiresVerification = requiresVerification; self.externalGate = externalGate; self.cacheLifetimeNs = cacheLifetimeNs
    }

    @inline(__always) var isVerified: Bool { !permanentlyRevoked && (!requiresVerification || (verifiedEpoch != 0 && verifiedEpoch == authEpoch)) }
    @inline(__always) var isOpen: Bool { !permanentlyRevoked && externalGate && isVerified }

    mutating func setGate(open: Bool, seq: UInt64, suspendSeq: UInt64 = 0, nowNs: UInt64, cacheLifetimeNs: UInt64) -> (accepted: Bool, suspendAdvanced: Bool) {
        var suspendAdv = false
        if suspendSeq > appliedSuspendSeq { appliedSuspendSeq = suspendSeq; suspendAdv = true }
        guard !permanentlyRevoked, seq > gateSeq else { return (false, suspendAdv) }
        gateSeq = seq; externalGate = open
        if !open { invalidateVerification(nowNs: nowNs, cacheLifetimeNs: cacheLifetimeNs) }
        return (true, suspendAdv)
    }

    mutating func suspend(suspendSeq: UInt64, nowNs: UInt64, cacheLifetimeNs: UInt64) {
        guard !permanentlyRevoked else { return }
        if suspendSeq > 0 { guard suspendSeq > appliedSuspendSeq else { return }; appliedSuspendSeq = suspendSeq }
        invalidateVerification(nowNs: nowNs, cacheLifetimeNs: cacheLifetimeNs)
    }

    mutating func submitEvidence(epoch: UInt64, requestedAtNs: UInt64, ok: Bool, nowNs: UInt64, cacheLifetimeNs: UInt64) -> AuthCommitResult {
        guard !permanentlyRevoked else { return .permanentlyClosed }
        guard epoch == authEpoch else { return .staleEpoch }
        if !ok { invalidateVerification(nowNs: nowNs, cacheLifetimeNs: cacheLifetimeNs); return .staleEpoch }
        guard requestedAtNs > freshnessDeadlineNs else {
            let rem = nowNs > freshnessDeadlineNs ? 0 : ((freshnessDeadlineNs - nowNs) == UInt64.max ? UInt64.max : (freshnessDeadlineNs - nowNs + 1))
            return .staleCache(remainingWaitNs: rem)
        }
        let wasVerified = (verifiedEpoch == authEpoch)
        verifiedEpoch = authEpoch
        return .authorized(newlyVerified: !wasVerified, opened: isOpen)
    }

    mutating func revokePermanently(nowNs: UInt64, cacheLifetimeNs: UInt64) {
        permanentlyRevoked = true; externalGate = false; invalidateVerification(nowNs: nowNs, cacheLifetimeNs: cacheLifetimeNs)
    }

    private mutating func invalidateVerification(nowNs: UInt64, cacheLifetimeNs: UInt64) {
        verifiedEpoch = 0; authEpoch &+= 1
        let dl = nowNs.saturatingAdd(cacheLifetimeNs)
        if dl > freshnessDeadlineNs { freshnessDeadlineNs = dl }
    }
}

// MARK: - Capture Pure State Machine

internal struct CaptureConsumerState: Equatable, Sendable {
    let id: RouteConsumerID
    var initialized: Bool = false
    var recordingInitialized: Bool = false
    var recording: Bool = false
    var admSync: AdmSyncState = .idle
    var auth: ConsumerAuthState
    var minCapturePos: UInt64
    var minAuthEpoch: UInt64
    var minHostTime: UInt64 = 0

    @inline(__always) func isDeliverable(streamActive: Bool, streamVersion: UInt64, shuttingDown: Bool) -> Bool {
        !shuttingDown && streamActive && initialized && recording && auth.isOpen && admSync == .ready(version: streamVersion)
    }

    @inline(__always) func allowsHostTime(_ frameHostTime: UInt64) -> Bool {
        frameHostTime != 0 && frameHostTime >= minHostTime
    }
}

internal struct CaptureFrameAction: Equatable, Sendable {
    var deliverMask: UInt8 = 0
    var bumpRingAuthEpoch: Bool = false
    var setCaptureAccepting: Bool? = nil
    var discardTo: UInt64? = nil
}

internal struct CaptureStepResult: Equatable, Sendable {
    enum Reply: Equatable, Sendable { case none, allocate(RouteConsumerID?), bool(Bool), authCommit(AuthCommitResult) }
    struct ADMNotify: Equatable, Sendable { let id: RouteConsumerID; let opID: UInt64 }

    var reply: Reply = .none
    var leaf0: RouteConsumerID = 0, leaf1: RouteConsumerID = 0
    var bumpRingAuthEpoch: Bool = false
    var setCaptureAccepting: Bool? = nil
    var discardCaptureRingTo: UInt64? = nil
    var admNotify0: ADMNotify? = nil, admNotify1: ADMNotify? = nil
    var deliverMask: UInt8 = 0
    var unavailable0: RouteConsumerID = 0, unavailable1: RouteConsumerID = 0
    var release0: RouteConsumerID = 0, release1: RouteConsumerID = 0

    @inline(__always) mutating func addLeaf(_ id: RouteConsumerID) { if leaf0 == 0 || leaf0 == id { leaf0 = id } else { leaf1 = id } }
    @inline(__always) mutating func addADMNotify(_ id: RouteConsumerID, opID: UInt64) { let n = ADMNotify(id: id, opID: opID); if admNotify0 == nil { admNotify0 = n } else { admNotify1 = n } }
    @inline(__always) mutating func addUnavailable(_ id: RouteConsumerID) { if unavailable0 == 0 { unavailable0 = id } else { unavailable1 = id } }
    @inline(__always) mutating func addRelease(_ id: RouteConsumerID) { if release0 == 0 { release0 = id } else { release1 = id } }
    @inline(__always) var boolReply: Bool { if case .bool(let v) = reply { return v }; return false }
    @inline(__always) var allocatedID: RouteConsumerID? { if case .allocate(let id) = reply { return id }; return nil }
    @inline(__always) var authCommitReply: AuthCommitResult { if case .authCommit(let r) = reply { return r }; return .permanentlyClosed }
}

internal struct CaptureRouteMachine: Equatable, Sendable {
    static let maxConsumers = 2
    static let defaultCacheLifetimeNs: UInt64 = 60_000_000
    static let defaultAdmWaitTicks: UInt64 = 20
    static let defaultAdmProbeTicks: UInt64 = 20

    enum Event: Equatable, Sendable {
        case allocate(requiresVerification: Bool, externalGate: Bool, reservePos: UInt64, writePos: UInt64)
        case configureAuth(id: RouteConsumerID, requiresVerification: Bool, externalGate: Bool, cacheLifetimeNs: UInt64? = nil, reservePos: UInt64, writePos: UInt64)
        case admInit(id: RouteConsumerID), admInitRec(id: RouteConsumerID)
        case admStartRec(id: RouteConsumerID, nowTick: UInt64, reservePos: UInt64, writePos: UInt64)
        case admStopRec(id: RouteConsumerID, reservePos: UInt64, writePos: UInt64)
        case admTerminate(id: RouteConsumerID, nowNs: UInt64, reservePos: UInt64, writePos: UInt64)
        case retire(id: RouteConsumerID, nowNs: UInt64, reservePos: UInt64, writePos: UInt64)
        case setGate(id: RouteConsumerID, open: Bool, seq: UInt64, suspendSeq: UInt64 = 0, nowNs: UInt64, reservePos: UInt64, writePos: UInt64)
        case suspendAuth(id: RouteConsumerID, suspendSeq: UInt64, nowNs: UInt64, reservePos: UInt64, writePos: UInt64)
        case submitAuthEvidence(id: RouteConsumerID, epoch: UInt64, requestedAtNs: UInt64, ok: Bool, nowNs: UInt64, reservePos: UInt64, writePos: UInt64)
        case streamWillStop(reservePos: UInt64, writePos: UInt64)
        case streamWillStart(timing: StreamTiming, nowTick: UInt64, reservePos: UInt64, writePos: UInt64)
        case admNotified(id: RouteConsumerID, opID: UInt64, reservePos: UInt64, writePos: UInt64)
        case processRunTick(nowTick: UInt64, nowNs: UInt64, reservePos: UInt64, writePos: UInt64)
        case overrun(reservePos: UInt64, writePos: UInt64)
        case shutdown(nowNs: UInt64, reservePos: UInt64, writePos: UInt64)
    }

    var streamActive: Bool, streamVersion: UInt64, timing: StreamTiming
    var captureReservePos: UInt64 = 0, captureWritePos: UInt64 = 0, captureAuthEpoch: UInt64 = 1, captureAccepting: Bool = false
    var nextConsumerID: RouteConsumerID = 1, nextOpID: UInt64 = 1
    var slots = Fixed2Slots<CaptureConsumerState>()
    var shuttingDown: Bool = false
    let cacheLifetimeNs: UInt64, admWaitTicks: UInt64, admProbeTicks: UInt64

    init(
        timing: StreamTiming = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.01, latency: 0),
        streamActive: Bool = false, streamVersion: UInt64 = 1,
        cacheLifetimeNs: UInt64 = CaptureRouteMachine.defaultCacheLifetimeNs,
        admWaitTicks: UInt64 = CaptureRouteMachine.defaultAdmWaitTicks,
        admProbeTicks: UInt64 = CaptureRouteMachine.defaultAdmProbeTicks
    ) {
        self.timing = timing; self.streamActive = streamActive; self.streamVersion = max(1, streamVersion)
        self.cacheLifetimeNs = cacheLifetimeNs; self.admWaitTicks = admWaitTicks; self.admProbeTicks = admProbeTicks
    }

    @inline(__always) func slotIndex(for id: RouteConsumerID) -> Int? { slots.slot0?.id == id ? 0 : (slots.slot1?.id == id ? 1 : nil) }
    @inline(__always) func consumer(id: RouteConsumerID) -> CaptureConsumerState? { slotIndex(for: id).flatMap { slots[$0] } }
    @inline(__always) var consumerCount: Int { slots.count }
    @inline(__always) var hasPendingADMNotification: Bool {
        (slots.slot0.map { if case .notifying = $0.admSync { return true }; return false } ?? false)
            || (slots.slot1.map { if case .notifying = $0.admSync { return true }; return false } ?? false)
    }

    mutating func stepFrameTick(frameStartPos: UInt64, frameCount: UInt64, frameHostTime: UInt64, frameMinAuthEpoch: UInt64, nowHostTime: UInt64, reservePos: UInt64, writePos: UInt64, revokedMask: UInt8, suspendedMask: UInt8) -> CaptureFrameAction {
        advanceCursors(reservePos: reservePos, writePos: writePos)
        var act = CaptureFrameAction()
        guard !shuttingDown, streamActive, frameCount > 0 else { return act }
        let prevDel = deliverabilityMask()
        var revokedAny = false
        if (revokedMask & 1) != 0, var c = slots.slot0, !c.auth.permanentlyRevoked {
            c.auth.revokePermanently(nowNs: 0, cacheLifetimeNs: cacheLifetimeNs); slots.slot0 = c; revokedAny = true
        }
        if (revokedMask & 2) != 0, var c = slots.slot1, !c.auth.permanentlyRevoked {
            c.auth.revokePermanently(nowNs: 0, cacheLifetimeNs: cacheLifetimeNs); slots.slot1 = c; revokedAny = true
        }
        if revokedAny { reconcileDeliverabilityMask(previous: prevDel, nowHostTime: nowHostTime, bumpEpoch: &act.bumpRingAuthEpoch, setAccepting: &act.setCaptureAccepting, discardTo: &act.discardTo) }
        if let c = slots.slot0, (revokedMask & 1) == 0, (suspendedMask & 1) == 0,
           c.isDeliverable(streamActive: streamActive, streamVersion: streamVersion, shuttingDown: shuttingDown),
           frameStartPos >= c.minCapturePos, frameMinAuthEpoch >= c.minAuthEpoch,
           c.allowsHostTime(frameHostTime) { act.deliverMask |= 1 }
        if let c = slots.slot1, (revokedMask & 2) == 0, (suspendedMask & 2) == 0,
           c.isDeliverable(streamActive: streamActive, streamVersion: streamVersion, shuttingDown: shuttingDown),
           frameStartPos >= c.minCapturePos, frameMinAuthEpoch >= c.minAuthEpoch,
           c.allowsHostTime(frameHostTime) { act.deliverMask |= 2 }
        return act
    }

    mutating func step(_ event: Event, nowHostTime: UInt64 = 0) -> CaptureStepResult {
        var r = CaptureStepResult()
        let prevDel = deliverabilityMask()
        switch event {
        case let .allocate(reqVer, extGate, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            guard !shuttingDown, let s = slots.firstFreeSlot() else { r.reply = .allocate(nil); return r }
            let id = nextConsumerID; nextConsumerID &+= 1
            slots[s] = CaptureConsumerState(id: id, auth: ConsumerAuthState(requiresVerification: reqVer, externalGate: extGate, cacheLifetimeNs: cacheLifetimeNs), minCapturePos: captureReservePos, minAuthEpoch: captureAuthEpoch, minHostTime: nowHostTime)
            r.addLeaf(id); r.reply = .allocate(id)
        case let .configureAuth(id, reqVer, extGate, customCacheNs, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            guard let s = slotIndex(for: id), var c = slots[s], !c.auth.permanentlyRevoked else { r.reply = .bool(false); return r }
            c.auth.requiresVerification = reqVer; c.auth.externalGate = extGate
            if let customCacheNs { c.auth.cacheLifetimeNs = customCacheNs }
            if reqVer { c.auth.verifiedEpoch = 0 }
            slots[s] = c; reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r); r.addLeaf(id); r.reply = .bool(true)
        case let .admInit(id):
            guard let s = slotIndex(for: id), var c = slots[s], !c.auth.permanentlyRevoked, !shuttingDown else { r.reply = .bool(false); return r }
            c.initialized = true; slots[s] = c; reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r); r.addLeaf(id); r.reply = .bool(true)
        case let .admInitRec(id):
            guard let s = slotIndex(for: id), var c = slots[s], c.initialized, !c.auth.permanentlyRevoked, !shuttingDown else { r.reply = .bool(false); return r }
            c.recordingInitialized = true; slots[s] = c; r.addLeaf(id); r.reply = .bool(true)
        case let .admStartRec(id, nowTick, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            guard let s = slotIndex(for: id), var c = slots[s], c.initialized, !c.auth.permanentlyRevoked, !shuttingDown else { r.reply = .bool(false); return r }
            c.recording = true; c.minCapturePos = max(c.minCapturePos, captureReservePos)
            if streamActive {
                let op = nextOpID; nextOpID &+= 1
                c.admSync = .notifying(opID: op, startTick: nowTick, probed: false)
                slots[s] = c; r.addADMNotify(id, opID: op)
            } else { c.admSync = .idle; slots[s] = c }
            reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r); r.addLeaf(id); r.reply = .bool(true)
        case let .admStopRec(id, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            guard let s = slotIndex(for: id), var c = slots[s] else { r.reply = .bool(true); return r }
            c.recording = false; c.recordingInitialized = false; c.admSync = .idle; c.minCapturePos = max(c.minCapturePos, captureReservePos)
            slots[s] = c; reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r); r.addLeaf(id); r.reply = .bool(true)
        case let .admTerminate(id, nowNs, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            removeConsumer(id: id, nowNs: nowNs, notifyUnavailable: false, into: &r); reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r); r.reply = .bool(true)
        case let .retire(id, nowNs, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            removeConsumer(id: id, nowNs: nowNs, notifyUnavailable: false, into: &r); reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r)
        case let .setGate(id, open, seq, sSeq, nowNs, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            guard let s = slotIndex(for: id), var c = slots[s] else { r.reply = .bool(false); return r }
            let (acc, suspAdv) = c.auth.setGate(open: open, seq: seq, suspendSeq: sSeq, nowNs: nowNs, cacheLifetimeNs: c.auth.cacheLifetimeNs)
            if acc { c.minCapturePos = max(c.minCapturePos, captureReservePos) }
            slots[s] = c
            if acc || suspAdv { reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r); r.addLeaf(id) }
            r.reply = .bool(acc)
        case let .suspendAuth(id, sSeq, nowNs, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            guard let s = slotIndex(for: id), var c = slots[s] else { return r }
            c.auth.suspend(suspendSeq: sSeq, nowNs: nowNs, cacheLifetimeNs: c.auth.cacheLifetimeNs); c.minCapturePos = max(c.minCapturePos, captureReservePos)
            slots[s] = c; reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r); r.addLeaf(id)
        case let .submitAuthEvidence(id, ep, reqNs, ok, nowNs, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            guard let s = slotIndex(for: id), var c = slots[s] else { r.reply = .authCommit(.permanentlyClosed); return r }
            let res = c.auth.submitEvidence(epoch: ep, requestedAtNs: reqNs, ok: ok, nowNs: nowNs, cacheLifetimeNs: c.auth.cacheLifetimeNs)
            if !ok { c.minCapturePos = max(c.minCapturePos, captureReservePos) }
            slots[s] = c; reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r); r.addLeaf(id); r.reply = .authCommit(res)
        case let .streamWillStop(rp, wp):
            advanceCursors(reservePos: rp, writePos: wp); streamActive = false; streamVersion &+= 1
            if var c = slots.slot0 { c.admSync = .idle; c.minCapturePos = max(c.minCapturePos, captureReservePos); slots.slot0 = c; r.addLeaf(c.id) }
            if var c = slots.slot1 { c.admSync = .idle; c.minCapturePos = max(c.minCapturePos, captureReservePos); slots.slot1 = c; r.addLeaf(c.id) }
            r.discardCaptureRingTo = captureWritePos; reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r)
        case let .streamWillStart(newTiming, nowTick, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp); streamActive = true; streamVersion &+= 1; timing = newTiming
            r.discardCaptureRingTo = captureWritePos
            for s in 0..<2 {
                guard var c = slots[s] else { continue }
                c.minCapturePos = max(c.minCapturePos, captureReservePos)
                if c.recording && c.initialized && !c.auth.permanentlyRevoked && !shuttingDown {
                    let op = nextOpID; nextOpID &+= 1
                    c.admSync = .notifying(opID: op, startTick: nowTick, probed: false); slots[s] = c
                    r.addLeaf(c.id); r.addADMNotify(c.id, opID: op)
                } else { c.admSync = .idle; slots[s] = c; r.addLeaf(c.id) }
            }
            reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r)
        case let .admNotified(id, opID, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            guard let s = slotIndex(for: id), var c = slots[s], !shuttingDown, streamActive, c.initialized, c.recording, !c.auth.permanentlyRevoked,
                  case let .notifying(pendingOp, _, _) = c.admSync, pendingOp == opID else { return r }
            c.admSync = .ready(version: streamVersion); c.minCapturePos = max(c.minCapturePos, captureReservePos)
            slots[s] = c; reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r); r.addLeaf(id)
        case let .processRunTick(nowTick, nowNs, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp)
            var retireMask: UInt8 = 0
            for s in 0..<2 {
                guard var c = slots[s], case let .notifying(opID, startTick, probed) = c.admSync else { continue }
                if !probed && nowTick >= startTick.saturatingAdd(admWaitTicks) {
                    c.admSync = .notifying(opID: opID, startTick: nowTick, probed: true); slots[s] = c
                } else if probed && nowTick >= startTick.saturatingAdd(admProbeTicks) { retireMask |= UInt8(1 << s) }
            }
            if (retireMask & 1) != 0, let c = slots.slot0 { removeConsumer(id: c.id, nowNs: nowNs, notifyUnavailable: true, into: &r) }
            if (retireMask & 2) != 0, let c = slots.slot1 { removeConsumer(id: c.id, nowNs: nowNs, notifyUnavailable: true, into: &r) }
            if retireMask != 0 { reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r) }
        case let .overrun(rp, wp):
            advanceCursors(reservePos: rp, writePos: wp); r.discardCaptureRingTo = captureWritePos
            if var c = slots.slot0 { c.minCapturePos = max(c.minCapturePos, captureReservePos); slots.slot0 = c }
            if var c = slots.slot1 { c.minCapturePos = max(c.minCapturePos, captureReservePos); slots.slot1 = c }
        case let .shutdown(nowNs, rp, wp):
            advanceCursors(reservePos: rp, writePos: wp); shuttingDown = true
            if let c = slots.slot0 { removeConsumer(id: c.id, nowNs: nowNs, notifyUnavailable: false, into: &r) }
            if let c = slots.slot1 { removeConsumer(id: c.id, nowNs: nowNs, notifyUnavailable: false, into: &r) }
            r.discardCaptureRingTo = captureWritePos; reconcileDeliverability(previous: prevDel, nowHostTime: nowHostTime, into: &r)
        }
        return r
    }

    @inline(__always) private mutating func advanceCursors(reservePos: UInt64, writePos: UInt64) {
        if writePos > captureWritePos { captureWritePos = writePos }
        let res = max(reservePos, captureWritePos)
        if res > captureReservePos { captureReservePos = res }
    }

    @inline(__always) private func deliverabilityMask() -> UInt8 {
        var m: UInt8 = 0
        if let c = slots.slot0, c.isDeliverable(streamActive: streamActive, streamVersion: streamVersion, shuttingDown: shuttingDown) { m |= 1 }
        if let c = slots.slot1, c.isDeliverable(streamActive: streamActive, streamVersion: streamVersion, shuttingDown: shuttingDown) { m |= 2 }
        return m
    }

    private mutating func removeConsumer(id: RouteConsumerID, nowNs: UInt64, notifyUnavailable: Bool, into r: inout CaptureStepResult) {
        guard let s = slotIndex(for: id), var c = slots[s] else { return }
        slots[s] = nil; c.auth.revokePermanently(nowNs: nowNs, cacheLifetimeNs: cacheLifetimeNs)
        r.addLeaf(id)
        if notifyUnavailable { r.addUnavailable(id) }
        r.addRelease(id)
    }

    private mutating func reconcileDeliverability(previous: UInt8, nowHostTime: UInt64, into r: inout CaptureStepResult) {
        var bump = false, setAcc: Bool? = nil, disc: UInt64? = nil
        reconcileDeliverabilityMask(previous: previous, nowHostTime: nowHostTime, bumpEpoch: &bump, setAccepting: &setAcc, discardTo: &disc)
        if bump { r.bumpRingAuthEpoch = true }
        if let a = setAcc { r.setCaptureAccepting = a }
        if let d = disc { r.discardCaptureRingTo = d }
    }

    @inline(__always) private mutating func reconcileDeliverabilityMask(previous: UInt8, nowHostTime: UInt64, bumpEpoch: inout Bool, setAccepting: inout Bool?, discardTo: inout UInt64?) {
        var anyDel = false, openedAny = false
        if var c = slots.slot0 {
            let nowDel = c.isDeliverable(streamActive: streamActive, streamVersion: streamVersion, shuttingDown: shuttingDown)
            if (previous & 1) == 0 && nowDel {
                captureAuthEpoch &+= 1; bumpEpoch = true; openedAny = true
                c.minCapturePos = max(c.minCapturePos, captureReservePos); c.minAuthEpoch = captureAuthEpoch
                if nowHostTime > c.minHostTime { c.minHostTime = nowHostTime }
                slots.slot0 = c
            }
            if nowDel { anyDel = true }
        }
        if var c = slots.slot1 {
            let nowDel = c.isDeliverable(streamActive: streamActive, streamVersion: streamVersion, shuttingDown: shuttingDown)
            if (previous & 2) == 0 && nowDel {
                if !openedAny { captureAuthEpoch &+= 1; bumpEpoch = true }
                c.minCapturePos = max(c.minCapturePos, captureReservePos); c.minAuthEpoch = captureAuthEpoch
                if nowHostTime > c.minHostTime { c.minHostTime = nowHostTime }
                slots.slot1 = c
            }
            if nowDel { anyDel = true }
        }
        if anyDel != captureAccepting { captureAccepting = anyDel; setAccepting = anyDel; if !anyDel { discardTo = captureWritePos } }
    }
}
