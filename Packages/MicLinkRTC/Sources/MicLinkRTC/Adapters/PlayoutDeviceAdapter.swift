// SPDX-License-Identifier: MIT

import CMicLinkRT
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

public final class PlayoutDeviceAdapter: NSObject, LKRTCAudioDevice, RouteAudioAuthorizing, @unchecked Sendable {
    public static let defaultTimerTiming = PlayoutRouteMachine.defaultOutputTiming
    internal let consumerID: RouteConsumerID
    private weak var router: PlayoutRouter?
    internal let worker: PlayoutWorker
    internal let handle: RouteConsumerHandle
    /// Tracks the `LKRTCAudioDevice` protocol init lifecycle independently of consumer retirement so
    /// WebRTC's `ObjCAudioDevice::Terminate()` always invokes `terminateDevice()` and releases us.
    private let admInitialized = CMicAtomicBool(false)

    internal init(router: PlayoutRouter, worker: PlayoutWorker, handle: RouteConsumerHandle) {
        self.consumerID = handle.id; self.router = router; self.worker = worker; self.handle = handle
        super.init()
    }
    deinit { _ = retireAndDetach(retainUntilReleased: nil) }

    internal var isRevokedAtomically: Bool { handle.revoked.load() }
    internal var isPermanentlyRevoked: Bool { handle.revoked.load() || handle.leafLock.withLock { $0.permanentlyRevoked } }
    internal var isBoundaryVerified: Bool { !handle.revoked.load() && handle.leafLock.withLock { $0.isVerified && $0.appliedSuspendSeq == handle.suspendSeq.load() } }
    internal var isAudioAuthorized: Bool { !handle.revoked.load() && handle.leafLock.withLock { $0.isOpen && $0.appliedSuspendSeq == handle.suspendSeq.load() } }
    internal var currentAuthEpoch: UInt64 { handle.leafLock.withLock { $0.authEpoch } }
    internal var freshnessDeadlineNs: UInt64 { handle.leafLock.withLock { $0.freshnessDeadlineNs } }

    @discardableResult internal func configureLinkAuthorization(requiresVerification: Bool, externalGate: Bool, cacheLifetimeNs: UInt64, onWorkerUnavailable: @escaping @Sendable () -> Void) -> Bool {
        handle.metaLock.withLockUnchecked { $0.onWorkerUnavailable = onWorkerUnavailable }
        return router?.callSync { worker.enqueue(.configureAuth(id: self.consumerID, requiresVerification: requiresVerification, externalGate: externalGate, cacheLifetimeNs: cacheLifetimeNs, reply: $0)) } ?? false
    }
    internal func beginStatisticsCollection(nowNs: UInt64) -> StatisticsCollectionToken {
        let s = handle.leafLock.withLock { ($0.authEpoch, $0.freshnessDeadlineNs) }
        return StatisticsCollectionToken(epoch: s.0, requestedAtMonotonicNs: nowNs, freshnessDeadlineNs: s.1)
    }
    internal func remainingFreshnessWaitNs(nowNs: UInt64) -> UInt64 {
        let dl = handle.leafLock.withLock { $0.freshnessDeadlineNs }
        return nowNs > dl ? 0 : ((dl - nowNs) == UInt64.max ? UInt64.max : (dl - nowNs + 1))
    }
    @discardableResult internal func setExternalGateSyncOutcome(_ open: Bool, nowNs: UInt64) -> Bool? {
        guard let router else { return nil }
        return router.callSync { reply in
            handle.controlSeqLock.withLock { _ in
                let seq = handle.gateSeq.addAndFetch(1), sSeq: UInt64 = open ? 0 : handle.suspendSeq.addAndFetch(1)
                if !open { cmic_playout_ring_suspend(worker.ring, consumerID) }
                worker.enqueue(.setGate(id: self.consumerID, open: open, seq: seq, suspendSeq: sSeq, nowNs: nowNs, reply: reply))
            }
        }
    }
    @discardableResult internal func setExternalGateSync(_ open: Bool, nowNs: UInt64) -> Bool {
        setExternalGateSyncOutcome(open, nowNs: nowNs) ?? false
    }
    @discardableResult internal func requestSuspendAuthAsync(nowNs: UInt64) -> UInt64 {
        handle.controlSeqLock.withLock { _ in
            let sSeq = handle.suspendSeq.addAndFetch(1)
            cmic_playout_ring_suspend(worker.ring, consumerID)
            worker.enqueue(.suspendAuth(id: self.consumerID, suspendSeq: sSeq, nowNs: nowNs, reply: nil))
            return sSeq
        }
    }
    internal func completeSuspendAuthSync(suspendSeq: UInt64, nowNs: UInt64) -> (epoch: UInt64, freshnessDeadlineNs: UInt64)? {
        guard !handle.revoked.load() else { return nil }
        let res: (UInt64, UInt64)? = router?.callSync { worker.enqueue(.suspendAuth(id: self.consumerID, suspendSeq: suspendSeq, nowNs: nowNs, reply: $0)) }
        return res.map { (epoch: $0.0, freshnessDeadlineNs: $0.1) }
    }
    internal func submitAuthEvidenceSync(collection: StatisticsCollectionToken, ok: Bool, nowNs: UInt64) -> AuthCommitResult {
        guard !handle.revoked.load() else { return .permanentlyClosed }
        if !ok { cmic_playout_ring_suspend(worker.ring, consumerID) }
        return router?.callSync { worker.enqueue(.submitAuthEvidence(id: self.consumerID, epoch: collection.epoch, requestedAtNs: collection.requestedAtMonotonicNs, ok: ok, nowNs: nowNs, reply: $0)) } ?? .permanentlyClosed
    }
    internal func revokeAtomically() { handle.revoked.store(true); cmic_playout_ring_suspend(worker.ring, consumerID) }
    @discardableResult internal func retireAndDetach(retainUntilReleased: AnyObject?) -> Bool {
        revokeAtomically(); router?.removeAdapterRegistration(consumerID, adapter: self)
        if let retainUntilReleased { handle.retainUntilReleased(retainUntilReleased) }
        guard let router else { worker.enqueue(.retire(id: consumerID, nowNs: cmic_monotonic_now_ns(), reply: nil)); return false }
        return router.callSync({ worker.enqueue(.retire(id: self.consumerID, nowNs: cmic_monotonic_now_ns(), reply: $0)) }) == nil
    }

    public var pulledCallbacks: Int64 { handle.audioCallbacks.load() }
    public var pulledFrames: Int64 { handle.audioFrames.load() }
    public var nonSilentCallbacks: Int64 { handle.nonSilentCallbacks.load() }
    public var drainTickCount: Int64 { handle.discardCallbacks.load() }
    public var isDeviceEligible: Bool { !handle.revoked.load() && handle.leafLock.withLock { $0.isReadyForAudio } }
    public var notificationCounts: (interrupted: Int, parametersChanged: Int) { handle.leafLock.withLock { ($0.interruptionNotifications, $0.parameterNotifications) } }

    @inline(__always) public func pullOnAudioThread(buffer: UnsafeMutablePointer<Int16>, frames: Int, format: PCMFormat) {
        guard frames > 0, format.channels > 0 else { return }
        guard !handle.revoked.load(), cmic_playout_ring_is_route_open(worker.ring, consumerID) else {
            memset(buffer, 0, frames &* format.channels &* MemoryLayout<Int16>.size); return
        }
        _ = cmic_playout_ring_pop(worker.ring, buffer, UInt32(frames), UInt32(max(0, Int(format.sampleRate.rounded()))), UInt32(format.channels), cmic_monotonic_now_ns())
    }
    public func detach() { _ = retireAndDetach(retainUntilReleased: nil) }

    public var deviceInputSampleRate: Double { 48_000 }
    public var inputIOBufferDuration: TimeInterval { 0.01 }
    public var inputNumberOfChannels: Int { 1 }
    public var inputLatency: TimeInterval { 0 }
    public var deviceOutputSampleRate: Double { handle.leafLock.withLock { $0.timing.format.sampleRate } }
    public var outputIOBufferDuration: TimeInterval { handle.leafLock.withLock { $0.timing.ioBufferSeconds } }
    public var outputNumberOfChannels: Int { handle.leafLock.withLock { $0.timing.format.channels } }
    public var outputLatency: TimeInterval { handle.leafLock.withLock { $0.timing.latencySeconds } }

    public var isInitialized: Bool { admInitialized.load() }
    public func initialize(with delegate: any LKRTCAudioDeviceDelegate) -> Bool {
        guard !handle.revoked.load() else { return false }
        let box = SendableBox(delegate)
        let ok = router?.callSync { worker.enqueue(.admInit(id: self.consumerID, delegate: box, reply: $0)) } ?? false
        if ok { admInitialized.store(true) }
        return ok
    }
    public func terminateDevice() -> Bool {
        admInitialized.store(false)
        revokeAtomically(); router?.removeAdapterRegistration(consumerID, adapter: self)
        guard let router else {
            worker.enqueue(.retire(id: consumerID, nowNs: cmic_monotonic_now_ns(), reply: nil))
            return true
        }
        return router.callSync { worker.enqueue(.admTerminate(id: self.consumerID, nowNs: cmic_monotonic_now_ns(), reply: $0)) } ?? true
    }
    public var isRecordingInitialized: Bool { false }
    public func initializeRecording() -> Bool { false }
    public var isRecording: Bool { false }
    public func startRecording() -> Bool { false }
    public func stopRecording() -> Bool { true }
    public var isPlayoutInitialized: Bool { handle.leafLock.withLock { $0.ioInitialized } }
    public func initializePlayout() -> Bool { guard !handle.revoked.load() else { return false }; return router?.callSync { worker.enqueue(.admInitPlay(id: self.consumerID, reply: $0)) } ?? false }
    public var isPlaying: Bool { handle.leafLock.withLock { $0.active } }
    public func startPlayout() -> Bool { guard !handle.revoked.load() else { return false }; return router?.callSync { worker.enqueue(.admStartPlay(id: self.consumerID, reply: $0)) } ?? false }
    public func stopPlayout() -> Bool { router?.callSync { worker.enqueue(.admStopPlay(id: self.consumerID, reply: $0)) } ?? false }
}
