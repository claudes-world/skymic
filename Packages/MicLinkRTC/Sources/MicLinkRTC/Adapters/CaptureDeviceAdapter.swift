// SPDX-License-Identifier: MIT

import CMicLinkRT
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

public final class CaptureDeviceAdapter: NSObject, LKRTCAudioDevice, RouteAudioAuthorizing, @unchecked Sendable {
    internal let consumerID: RouteConsumerID
    private weak var fanOut: CaptureFanOut?
    private let worker: CaptureWorker
    internal let handle: RouteConsumerHandle
    /// Tracks the `LKRTCAudioDevice` protocol init lifecycle independently of consumer retirement so
    /// WebRTC's `ObjCAudioDevice::Terminate()` always invokes `terminateDevice()` and releases us.
    private let admInitialized = CMicAtomicBool(false)

    internal init(fanOut: CaptureFanOut, worker: CaptureWorker, handle: RouteConsumerHandle) {
        self.consumerID = handle.id; self.fanOut = fanOut; self.worker = worker; self.handle = handle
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
        return fanOut?.callSync { worker.enqueue(.configureAuth(id: self.consumerID, requiresVerification: requiresVerification, externalGate: externalGate, cacheLifetimeNs: cacheLifetimeNs, reply: $0)) } ?? false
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
        guard let fanOut else { return nil }
        return fanOut.callSync { reply in
            handle.controlSeqLock.withLock { _ in
                let seq = handle.gateSeq.addAndFetch(1), sSeq: UInt64 = open ? 0 : handle.suspendSeq.addAndFetch(1)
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
            worker.enqueue(.suspendAuth(id: self.consumerID, suspendSeq: sSeq, nowNs: nowNs, reply: nil))
            return sSeq
        }
    }
    internal func completeSuspendAuthSync(suspendSeq: UInt64, nowNs: UInt64) -> (epoch: UInt64, freshnessDeadlineNs: UInt64)? {
        guard !handle.revoked.load() else { return nil }
        let res: (UInt64, UInt64)? = fanOut?.callSync { worker.enqueue(.suspendAuth(id: self.consumerID, suspendSeq: suspendSeq, nowNs: nowNs, reply: $0)) }
        return res.map { (epoch: $0.0, freshnessDeadlineNs: $0.1) }
    }
    internal func submitAuthEvidenceSync(collection: StatisticsCollectionToken, ok: Bool, nowNs: UInt64) -> AuthCommitResult {
        guard !handle.revoked.load() else { return .permanentlyClosed }
        return fanOut?.callSync { worker.enqueue(.submitAuthEvidence(id: self.consumerID, epoch: collection.epoch, requestedAtNs: collection.requestedAtMonotonicNs, ok: ok, nowNs: nowNs, reply: $0)) } ?? .permanentlyClosed
    }
    internal func revokeAtomically() { handle.revoked.store(true) }
    @discardableResult internal func retireAndDetach(retainUntilReleased: AnyObject?) -> Bool {
        handle.revoked.store(true)
        if let retainUntilReleased { handle.retainUntilReleased(retainUntilReleased) }
        guard let fanOut else { worker.enqueue(.retire(id: consumerID, nowNs: cmic_monotonic_now_ns(), reply: nil)); return false }
        return fanOut.callSync({ worker.enqueue(.retire(id: self.consumerID, nowNs: cmic_monotonic_now_ns(), reply: $0)) }) == nil
    }

    public var isGateOpen: Bool { !handle.revoked.load() && handle.leafLock.withLock { $0.isReadyForAudio } }
    public var isADMReady: Bool { handle.leafLock.withLock { $0.isADMReady } }
    public var deliveredCallbacks: Int64 { handle.audioCallbacks.load() }
    public var deliveredFrames: Int64 { handle.audioFrames.load() }
    public var formatMismatchCallbacks: Int64 { fanOut?.formatMismatchCallbacks ?? 0 }
    public var notificationCounts: (interrupted: Int, parametersChanged: Int) { handle.leafLock.withLock { ($0.interruptionNotifications, $0.parameterNotifications) } }
    public func setGate(_ open: Bool) { _ = setExternalGateSync(open, nowNs: cmic_monotonic_now_ns()) }
    public func detach() { _ = retireAndDetach(retainUntilReleased: nil) }

    public var deviceInputSampleRate: Double { handle.leafLock.withLock { $0.timing.format.sampleRate } }
    public var inputIOBufferDuration: TimeInterval { handle.leafLock.withLock { $0.timing.ioBufferSeconds } }
    public var inputNumberOfChannels: Int { handle.leafLock.withLock { $0.timing.format.channels } }
    public var inputLatency: TimeInterval { handle.leafLock.withLock { $0.timing.latencySeconds } }
    public var deviceOutputSampleRate: Double { 48_000 }
    public var outputIOBufferDuration: TimeInterval { 0.01 }
    public var outputNumberOfChannels: Int { 1 }
    public var outputLatency: TimeInterval { 0 }

    public var isInitialized: Bool { admInitialized.load() }
    public func initialize(with delegate: any LKRTCAudioDeviceDelegate) -> Bool {
        guard !handle.revoked.load() else { return false }
        let box = SendableBox(delegate)
        let ok = fanOut?.callSync { worker.enqueue(.admInit(id: self.consumerID, delegate: box, reply: $0)) } ?? false
        if ok { admInitialized.store(true) }
        return ok
    }
    public func terminateDevice() -> Bool {
        admInitialized.store(false)
        handle.revoked.store(true)
        guard let fanOut else {
            worker.enqueue(.retire(id: consumerID, nowNs: cmic_monotonic_now_ns(), reply: nil))
            return true
        }
        return fanOut.callSync { worker.enqueue(.admTerminate(id: self.consumerID, nowNs: cmic_monotonic_now_ns(), reply: $0)) } ?? true
    }
    public var isPlayoutInitialized: Bool { false }
    public func initializePlayout() -> Bool { true }
    public var isPlaying: Bool { false }
    public func startPlayout() -> Bool { true }
    public func stopPlayout() -> Bool { true }
    public var isRecordingInitialized: Bool { handle.leafLock.withLock { $0.ioInitialized } }
    public func initializeRecording() -> Bool { guard !handle.revoked.load() else { return false }; return fanOut?.callSync { worker.enqueue(.admInitRec(id: self.consumerID, reply: $0)) } ?? false }
    public var isRecording: Bool { handle.leafLock.withLock { $0.active } }
    public func startRecording() -> Bool { guard !handle.revoked.load() else { return false }; return fanOut?.callSync { worker.enqueue(.admStartRec(id: self.consumerID, reply: $0)) } ?? false }
    public func stopRecording() -> Bool { fanOut?.callSync { worker.enqueue(.admStopRec(id: self.consumerID, reply: $0)) } ?? false }
}
