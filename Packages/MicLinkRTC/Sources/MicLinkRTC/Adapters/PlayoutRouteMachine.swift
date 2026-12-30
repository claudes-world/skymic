// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore

internal struct PlayoutConsumerState: Equatable, Sendable {
    let id: RouteConsumerID
    var initialized: Bool = false
    var playoutInitialized: Bool = false
    var playing: Bool = false
    var admSync: AdmSyncState = .idle
    var lastNotifiedFormat: PCMFormat?
    var auth: ConsumerAuthState

    @inline(__always) func isPullable(formatVersion: UInt64, shuttingDown: Bool) -> Bool {
        !shuttingDown && initialized && playing && !auth.permanentlyRevoked && admSync == .ready(version: formatVersion)
    }
    @inline(__always) func isDeviceEligible(formatVersion: UInt64, shuttingDown: Bool) -> Bool {
        isPullable(formatVersion: formatVersion, shuttingDown: shuttingDown) && auth.isOpen
    }
}

internal struct PlayoutFrameAction: Equatable, Sendable {
    var pullToRingMask: UInt8 = 0
    var pullToDiscardMask: UInt8 = 0
    var flushRing: Bool = false
    var desiredActiveRouteID: RouteConsumerID = 0
}

internal struct PlayoutStepResult: Equatable, Sendable {
    enum Reply: Equatable, Sendable { case none, allocate(RouteConsumerID?), bool(Bool), authCommit(AuthCommitResult), route(RouteResult) }
    struct ADMNotify: Equatable, Sendable { let id: RouteConsumerID; let opID: UInt64 }

    var reply: Reply = .none
    var leaf0: RouteConsumerID = 0, leaf1: RouteConsumerID = 0
    var flushPlayoutRing: Bool = false
    var prefillPlayoutRing: Bool = false
    var admNotify0: ADMNotify? = nil, admNotify1: ADMNotify? = nil
    var unavailable0: RouteConsumerID = 0, unavailable1: RouteConsumerID = 0
    var release0: RouteConsumerID = 0, release1: RouteConsumerID = 0

    @inline(__always) mutating func addLeaf(_ id: RouteConsumerID) { if leaf0 == 0 || leaf0 == id { leaf0 = id } else { leaf1 = id } }
    @inline(__always) mutating func addADMNotify(_ id: RouteConsumerID, opID: UInt64) { let n = ADMNotify(id: id, opID: opID); if admNotify0 == nil { admNotify0 = n } else { admNotify1 = n } }
    @inline(__always) mutating func addUnavailable(_ id: RouteConsumerID) { if unavailable0 == 0 { unavailable0 = id } else { unavailable1 = id } }
    @inline(__always) mutating func addRelease(_ id: RouteConsumerID) { if release0 == 0 { release0 = id } else { release1 = id } }
    @inline(__always) var boolReply: Bool { if case .bool(let v) = reply { return v }; return false }
    @inline(__always) var allocatedID: RouteConsumerID? { if case .allocate(let id) = reply { return id }; return nil }
    @inline(__always) var authCommitReply: AuthCommitResult { if case .authCommit(let r) = reply { return r }; return .permanentlyClosed }
    @inline(__always) var routeReply: RouteResult { if case .route(let r) = reply { return r }; return .failed }
}

internal struct PlayoutRouteMachine: Equatable, Sendable {
    static let maxConsumers = 2
    static let defaultClientFormat = PCMFormat(sampleRate: 48_000, channels: 2)
    static let defaultOutputTiming = StreamTiming(defaultClientFormat, buffer: 0.01, latency: 0)

    enum Event: Equatable, Sendable {
        case allocate(requiresVerification: Bool, externalGate: Bool)
        case configureAuth(id: RouteConsumerID, requiresVerification: Bool, externalGate: Bool, cacheLifetimeNs: UInt64? = nil)
        case admInit(id: RouteConsumerID), admInitPlay(id: RouteConsumerID)
        case admStartPlay(id: RouteConsumerID, nowTick: UInt64), admStopPlay(id: RouteConsumerID)
        case admTerminate(id: RouteConsumerID, nowNs: UInt64), retire(id: RouteConsumerID, nowNs: UInt64)
        case setGate(id: RouteConsumerID, open: Bool, seq: UInt64, suspendSeq: UInt64 = 0, nowNs: UInt64)
        case suspendAuth(id: RouteConsumerID, suspendSeq: UInt64, nowNs: UInt64)
        case submitAuthEvidence(id: RouteConsumerID, epoch: UInt64, requestedAtNs: UInt64, ok: Bool, nowNs: UInt64)
        case setWanted(RouteConsumerID?), outputWillStop
        case outputWillStart(timing: StreamTiming, onDevice: Bool, nowTick: UInt64)
        case admNotified(id: RouteConsumerID, opID: UInt64), processRunTick(nowTick: UInt64, nowNs: UInt64)
        case shutdown(nowNs: UInt64)
    }

    var deviceRunning: Bool, outputTiming: StreamTiming, outputFormatVersion: UInt64
    var wanted: RouteConsumerID? = nil, activeRouted: RouteConsumerID? = nil
    var nextConsumerID: RouteConsumerID = 1, nextOpID: UInt64 = 1
    var slots = Fixed2Slots<PlayoutConsumerState>()
    var shuttingDown: Bool = false
    let cacheLifetimeNs: UInt64, admWaitTicks: UInt64, admProbeTicks: UInt64

    init(
        outputTiming: StreamTiming = PlayoutRouteMachine.defaultOutputTiming,
        deviceRunning: Bool = false, outputFormatVersion: UInt64 = 1,
        cacheLifetimeNs: UInt64 = CaptureRouteMachine.defaultCacheLifetimeNs,
        admWaitTicks: UInt64 = CaptureRouteMachine.defaultAdmWaitTicks,
        admProbeTicks: UInt64 = CaptureRouteMachine.defaultAdmProbeTicks
    ) {
        self.outputTiming = outputTiming; self.deviceRunning = deviceRunning; self.outputFormatVersion = max(1, outputFormatVersion)
        self.cacheLifetimeNs = cacheLifetimeNs; self.admWaitTicks = admWaitTicks; self.admProbeTicks = admProbeTicks
    }

    @inline(__always) func slotIndex(for id: RouteConsumerID) -> Int? { slots.slot0?.id == id ? 0 : (slots.slot1?.id == id ? 1 : nil) }
    @inline(__always) func consumer(id: RouteConsumerID) -> PlayoutConsumerState? { slotIndex(for: id).flatMap { slots[$0] } }
    @inline(__always) var consumerCount: Int { slots.count }

    @inline(__always) var desiredActiveRouteID: RouteConsumerID {
        guard !shuttingDown, deviceRunning, let active = activeRouted, let c = consumer(id: active),
              c.isDeviceEligible(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) else { return 0 }
        return active
    }
    @inline(__always) var hasPendingADMNotification: Bool {
        (slots.slot0.map { if case .notifying = $0.admSync { return true }; return false } ?? false)
            || (slots.slot1.map { if case .notifying = $0.admSync { return true }; return false } ?? false)
    }
    @inline(__always) var hasAnyPullableConsumer: Bool {
        (slots.slot0?.isPullable(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) ?? false)
            || (slots.slot1?.isPullable(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) ?? false)
    }

    mutating func stepFrameTick(revokedMask: UInt8, suspendedMask: UInt8) -> PlayoutFrameAction {
        var act = PlayoutFrameAction()
        guard !shuttingDown else { return act }
        var revokedAny = false
        if (revokedMask & 1) != 0, var c = slots.slot0, !c.auth.permanentlyRevoked {
            c.auth.revokePermanently(nowNs: 0, cacheLifetimeNs: cacheLifetimeNs); slots.slot0 = c; revokedAny = true
        }
        if (revokedMask & 2) != 0, var c = slots.slot1, !c.auth.permanentlyRevoked {
            c.auth.revokePermanently(nowNs: 0, cacheLifetimeNs: cacheLifetimeNs); slots.slot1 = c; revokedAny = true
        }
        if revokedAny { var pf = false; reconcileActiveRouteFlags(flush: &act.flushRing, prefill: &pf) }
        if let active = activeRouted, let s = slotIndex(for: active), (suspendedMask & UInt8(1 << s)) != 0 {
            activeRouted = nil; act.flushRing = true
        }
        if let c = slots.slot0, (revokedMask & 1) == 0, c.isPullable(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) {
            if deviceRunning && activeRouted == c.id && (suspendedMask & 1) == 0 && c.isDeviceEligible(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) {
                act.pullToRingMask |= 1
            } else { act.pullToDiscardMask |= 1 }
        }
        if let c = slots.slot1, (revokedMask & 2) == 0, c.isPullable(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) {
            if deviceRunning && activeRouted == c.id && (suspendedMask & 2) == 0 && c.isDeviceEligible(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) {
                act.pullToRingMask |= 2
            } else { act.pullToDiscardMask |= 2 }
        }
        act.desiredActiveRouteID = desiredActiveRouteID
        return act
    }

    mutating func step(_ event: Event) -> PlayoutStepResult {
        var r = PlayoutStepResult()
        switch event {
        case let .allocate(reqVer, extGate):
            guard !shuttingDown, let s = slots.firstFreeSlot() else { r.reply = .allocate(nil); return r }
            let id = nextConsumerID; nextConsumerID &+= 1
            slots[s] = PlayoutConsumerState(id: id, lastNotifiedFormat: outputTiming.format, auth: ConsumerAuthState(requiresVerification: reqVer, externalGate: extGate, cacheLifetimeNs: cacheLifetimeNs))
            r.addLeaf(id); r.reply = .allocate(id)
        case let .configureAuth(id, reqVer, extGate, customCacheNs):
            guard let s = slotIndex(for: id), var c = slots[s], !c.auth.permanentlyRevoked else { r.reply = .bool(false); return r }
            c.auth.requiresVerification = reqVer; c.auth.externalGate = extGate
            if let customCacheNs { c.auth.cacheLifetimeNs = customCacheNs }
            if reqVer { c.auth.verifiedEpoch = 0 }
            slots[s] = c; reconcileActiveRoute(into: &r); r.addLeaf(id); r.reply = .bool(true)
        case let .admInit(id):
            guard let s = slotIndex(for: id), var c = slots[s], !c.auth.permanentlyRevoked, !shuttingDown else { r.reply = .bool(false); return r }
            c.initialized = true; c.lastNotifiedFormat = outputTiming.format; slots[s] = c; r.addLeaf(id); r.reply = .bool(true)
        case let .admInitPlay(id):
            guard let s = slotIndex(for: id), var c = slots[s], c.initialized, !c.auth.permanentlyRevoked, !shuttingDown else { r.reply = .bool(false); return r }
            c.playoutInitialized = true; c.lastNotifiedFormat = outputTiming.format; slots[s] = c; r.addLeaf(id); r.reply = .bool(true)
        case let .admStartPlay(id, nowTick):
            guard let s = slotIndex(for: id), var c = slots[s], c.initialized, !c.auth.permanentlyRevoked, !shuttingDown else { r.reply = .bool(false); return r }
            c.playing = true
            if c.lastNotifiedFormat == outputTiming.format { c.admSync = .ready(version: outputFormatVersion); slots[s] = c }
            else { let op = nextOpID; nextOpID &+= 1; c.admSync = .notifying(opID: op, startTick: nowTick, probed: false); slots[s] = c; r.addADMNotify(id, opID: op) }
            reconcileActiveRoute(into: &r); r.addLeaf(id); r.reply = .bool(true)
        case let .admStopPlay(id):
            guard let s = slotIndex(for: id), var c = slots[s] else { r.reply = .bool(true); return r }
            c.playing = false; c.playoutInitialized = false; c.admSync = .idle
            slots[s] = c; reconcileActiveRoute(into: &r); r.addLeaf(id); r.reply = .bool(true)
        case let .admTerminate(id, nowNs):
            removeConsumer(id: id, nowNs: nowNs, notifyUnavailable: false, into: &r); reconcileActiveRoute(into: &r); r.reply = .bool(true)
        case let .retire(id, nowNs):
            removeConsumer(id: id, nowNs: nowNs, notifyUnavailable: false, into: &r); reconcileActiveRoute(into: &r)
        case let .setGate(id, open, seq, sSeq, nowNs):
            guard let s = slotIndex(for: id), var c = slots[s] else { r.reply = .bool(false); return r }
            let (acc, suspAdv) = c.auth.setGate(open: open, seq: seq, suspendSeq: sSeq, nowNs: nowNs, cacheLifetimeNs: c.auth.cacheLifetimeNs)
            slots[s] = c
            if acc || suspAdv {
                reconcileActiveRoute(into: &r)
                if suspAdv && desiredActiveRouteID == id { r.prefillPlayoutRing = true }
                r.addLeaf(id)
            }
            r.reply = .bool(acc)
        case let .suspendAuth(id, sSeq, nowNs):
            guard let s = slotIndex(for: id), var c = slots[s] else { return r }
            c.auth.suspend(suspendSeq: sSeq, nowNs: nowNs, cacheLifetimeNs: c.auth.cacheLifetimeNs); slots[s] = c
            reconcileActiveRoute(into: &r); r.addLeaf(id)
        case let .submitAuthEvidence(id, ep, reqNs, ok, nowNs):
            guard let s = slotIndex(for: id), var c = slots[s] else { r.reply = .authCommit(.permanentlyClosed); return r }
            let res = c.auth.submitEvidence(epoch: ep, requestedAtNs: reqNs, ok: ok, nowNs: nowNs, cacheLifetimeNs: c.auth.cacheLifetimeNs)
            slots[s] = c; reconcileActiveRoute(into: &r); r.addLeaf(id); r.reply = .authCommit(res)
        case let .setWanted(target):
            guard !shuttingDown else { r.reply = .route(.failed); return r }
            guard let targetID = target else { wanted = nil; activeRouted = nil; r.flushPlayoutRing = true; r.reply = .route(.cleared); return r }
            if let c = consumer(id: targetID), c.isDeviceEligible(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) {
                wanted = targetID
                if activeRouted != targetID {
                    activeRouted = targetID; r.flushPlayoutRing = true
                    if deviceRunning { r.prefillPlayoutRing = true }
                }
                r.reply = .route(.switched)
            } else { reconcileActiveRoute(into: &r); r.reply = .route(.failed) }
        case .outputWillStop:
            deviceRunning = false; r.flushPlayoutRing = true
        case let .outputWillStart(timing, onDevice, nowTick):
            let fmtChanged = (timing.format != outputTiming.format)
            outputTiming = timing; deviceRunning = onDevice; r.flushPlayoutRing = true
            if fmtChanged {
                outputFormatVersion &+= 1
                for s in 0..<2 {
                    guard var c = slots[s] else { continue }
                    if c.playing && c.initialized && !c.auth.permanentlyRevoked && !shuttingDown {
                        let op = nextOpID; nextOpID &+= 1
                        c.admSync = .notifying(opID: op, startTick: nowTick, probed: false); slots[s] = c
                        r.addLeaf(c.id); r.addADMNotify(c.id, opID: op)
                    } else { c.admSync = .idle; c.lastNotifiedFormat = timing.format; slots[s] = c; r.addLeaf(c.id) }
                }
            } else {
                if let c = slots.slot0 { r.addLeaf(c.id) }
                if let c = slots.slot1 { r.addLeaf(c.id) }
            }
            reconcileActiveRoute(into: &r)
            if desiredActiveRouteID != 0 { r.prefillPlayoutRing = true }
        case let .admNotified(id, opID):
            guard let s = slotIndex(for: id), var c = slots[s], !shuttingDown, c.initialized, c.playing, !c.auth.permanentlyRevoked,
                  case let .notifying(pendingOp, _, _) = c.admSync, pendingOp == opID else { return r }
            c.admSync = .ready(version: outputFormatVersion); c.lastNotifiedFormat = outputTiming.format; slots[s] = c
            reconcileActiveRoute(into: &r); r.addLeaf(id)
        case let .processRunTick(nowTick, nowNs):
            var retireMask: UInt8 = 0
            for s in 0..<2 {
                guard var c = slots[s], case let .notifying(opID, startTick, probed) = c.admSync else { continue }
                if !probed && nowTick >= startTick.saturatingAdd(admWaitTicks) {
                    c.admSync = .notifying(opID: opID, startTick: nowTick, probed: true); slots[s] = c
                } else if probed && nowTick >= startTick.saturatingAdd(admProbeTicks) { retireMask |= UInt8(1 << s) }
            }
            if (retireMask & 1) != 0, let c = slots.slot0 { removeConsumer(id: c.id, nowNs: nowNs, notifyUnavailable: true, into: &r) }
            if (retireMask & 2) != 0, let c = slots.slot1 { removeConsumer(id: c.id, nowNs: nowNs, notifyUnavailable: true, into: &r) }
            if retireMask != 0 { reconcileActiveRoute(into: &r) }
        case let .shutdown(nowNs):
            shuttingDown = true; wanted = nil; activeRouted = nil; r.flushPlayoutRing = true
            if let c = slots.slot0 { removeConsumer(id: c.id, nowNs: nowNs, notifyUnavailable: false, into: &r) }
            if let c = slots.slot1 { removeConsumer(id: c.id, nowNs: nowNs, notifyUnavailable: false, into: &r) }
        }
        return r
    }

    private mutating func removeConsumer(id: RouteConsumerID, nowNs: UInt64, notifyUnavailable: Bool, into r: inout PlayoutStepResult) {
        guard let s = slotIndex(for: id), var c = slots[s] else { return }
        slots[s] = nil; c.auth.revokePermanently(nowNs: nowNs, cacheLifetimeNs: cacheLifetimeNs)
        if wanted == id { wanted = nil }
        if activeRouted == id { activeRouted = nil; r.flushPlayoutRing = true }
        r.addLeaf(id)
        if notifyUnavailable { r.addUnavailable(id) }
        r.addRelease(id)
    }

    private mutating func reconcileActiveRoute(into r: inout PlayoutStepResult) {
        reconcileActiveRouteFlags(flush: &r.flushPlayoutRing, prefill: &r.prefillPlayoutRing)
    }

    @inline(__always) private mutating func reconcileActiveRouteFlags(flush: inout Bool, prefill: inout Bool) {
        if let cur = activeRouted, !(consumer(id: cur)?.isDeviceEligible(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) ?? false) {
            activeRouted = nil; flush = true
        }
        if let w = wanted {
            if consumer(id: w) == nil { wanted = nil }
            else if activeRouted != w, consumer(id: w)?.isDeviceEligible(formatVersion: outputFormatVersion, shuttingDown: shuttingDown) == true {
                activeRouted = w; flush = true; if deviceRunning { prefill = true }
            }
        } else if activeRouted != nil { activeRouted = nil; flush = true }
    }
}
