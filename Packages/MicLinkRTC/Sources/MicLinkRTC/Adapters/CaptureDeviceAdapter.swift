// SPDX-License-Identifier: MIT

import AudioToolbox
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

/// Isolated per-link sender `LKRTCAudioDevice` backed by one preallocated slot of `CaptureFanOut`
/// and controlled by one `CaptureAudioGate` (R1–R3).
public final class CaptureDeviceAdapter: NSObject, LKRTCAudioDevice, @unchecked Sendable {
    public let gate: CaptureAudioGate
    private weak var fanOut: CaptureFanOut?

    internal init(
        fanOut: CaptureFanOut,
        initialTiming: StreamTiming = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.01, latency: 0)
    ) {
        self.fanOut = fanOut
        self.gate = CaptureAudioGate(
            requiresBoundaryVerification: false,
            externalGateEnabled: false,
            initialTiming: initialTiming
        )
        super.init()
    }

    deinit {
        retireAndDetach(synchronouslyReconcileSink: false, retainUntilReclaimed: nil)
    }

    internal func bindToFanOutSlot(
        index: Int,
        slot: CaptureFanOutSlot,
        ownershipGeneration: UInt64,
        timing: StreamTiming,
        streamActive: Bool,
        streamVersion: UInt64 = 1
    ) {
        gate.bindSlot(
            index: index,
            slot: slot,
            ownershipGeneration: ownershipGeneration,
            timing: timing,
            streamActive: streamActive,
            streamVersion: streamVersion
        )
    }

    @discardableResult
    internal func reconcileStreamSnapshot(
        timing: StreamTiming,
        streamActive: Bool,
        streamVersion: UInt64
    ) -> Bool {
        let phase1 = gate.reconcileStreamSnapshotPhase1(
            timing: timing,
            streamActive: streamActive,
            streamVersion: streamVersion
        )
        switch phase1.status {
        case .stalled:
            return false
        case .staleOrRetired:
            return true
        case .prepared:
            guard streamActive, let rawDelegate = phase1.delegate else { return true }
            notifyInputTransitionSynchronously(delegate: rawDelegate)
            gate.reconcileStreamSnapshotPhase2(
                timing: timing,
                restartGeneration: phase1.restartGeneration,
                streamVersion: streamVersion
            )
            return true
        }
    }

    internal var isDetachedForTesting: Bool { gate.isDetachedForTesting }
    internal var hasInFlightAudioCallbacks: Bool { gate.hasInFlightCallbacks }
    internal var wantsCaptureSink: Bool { gate.wantsCaptureSink }

    internal func setTestingHookAfterFinalAuthReadBeforeDeliver(_ hook: (@Sendable () -> Void)?) {
        gate.setTestingHookAfterFinalAuthReadBeforeDeliver(hook)
    }

    internal func setTestingHookBeforeDeliveryRecheck(_ hook: (@Sendable () -> Void)?) {
        gate.setTestingHookBeforeDeliveryRecheck(hook)
    }

    internal func bindLinkAuthorization(
        _ authorization: LinkAudioAuthorization,
        onExternalGate: @escaping @Sendable (Bool) -> Void
    ) {
        gate.bindLinkAuthorization(authorization, onExternalGate: onExternalGate)
    }

    /// Single R1/R2 retirement & detach path: atomic retire + handoff to `CaptureFanOut.reclaimQueue`.
    internal func retireAndDetach(
        synchronouslyReconcileSink: Bool = true,
        retainUntilReclaimed: AnyObject? = nil
    ) {
        if let owner = fanOut {
            owner.retire(
                self,
                synchronouslyReconcileSink: synchronouslyReconcileSink,
                retainUntilReclaimed: retainUntilReclaimed
            )
            return
        }
        gate.retireSynchronously()
        let extraBox = RTUncheckedSendable(retainUntilReclaimed)
        DispatchQueue.global(qos: .utility).async { [gate] in
            if let slot = gate.currentSlot {
                _ = slot.lease.deactivateAndQuiesce(timeoutNs: nil, isInterrupted: nil)
            }
            gate.finishReclamationAfterDrain()
            withExtendedLifetime(extraBox.value) {}
        }
    }

    private func notifyInputTransitionSynchronously(delegate: any LKRTCAudioDeviceDelegate) {
        let delegateBox = RTUncheckedSendable(delegate)
        delegate.dispatchSync { [weak self] in
            guard let self, self.gate.isActiveForADMNotification else { return }
            delegateBox.value.notifyAudioInputInterrupted()
            delegateBox.value.notifyAudioInputParametersChange()
            self.gate.recordADMNotifications()
        }
    }

    // MARK: - Public gate & lifecycle API (unchanged)

    public var isGateOpen: Bool { gate.isEffectivelyOpenForAudio }
    public var deliveredCallbacks: Int64 { gate.deliveredCallbacks }
    public var deliveredFrames: Int64 { gate.deliveredFrames }
    public var formatMismatchCallbacks: Int64 { gate.formatMismatchCallbacks }
    public var notificationCounts: (interrupted: Int, parametersChanged: Int) { gate.notificationCounts }

    public func setGate(_ open: Bool) {
        gate.setExternalGate(open)
    }

    public func detach() {
        retireAndDetach(synchronouslyReconcileSink: true, retainUntilReclaimed: nil)
    }

    // MARK: - StreamEvent callbacks from CaptureFanOut

    internal func handleStreamWillStop(streamVersion: UInt64 = UInt64.max) {
        gate.handleStreamWillStop(streamVersion: streamVersion)
    }

    internal func prepareForStreamWillStart(
        timing: StreamTiming,
        streamVersion: UInt64 = UInt64.max
    ) -> (status: StreamPrepareStatus, restartGeneration: UInt64) {
        let prep = gate.prepareForStreamWillStart(timing: timing, streamVersion: streamVersion)
        guard prep.status == .prepared else { return (prep.status, prep.restartGeneration) }
        if let rawDelegate = prep.delegate {
            notifyInputTransitionSynchronously(delegate: rawDelegate)
        }
        return (.prepared, prep.restartGeneration)
    }

    internal func completeStreamDidStart(
        timing: StreamTiming,
        restartGeneration: UInt64,
        streamVersion: UInt64 = UInt64.max
    ) {
        gate.completeStreamDidStart(
            timing: timing,
            restartGeneration: restartGeneration,
            streamVersion: streamVersion
        )
    }

    // MARK: - LKRTCAudioDevice conformance (ADM thread — R3: never enters fanOut synchronously)

    public var deviceInputSampleRate: Double { gate.currentTiming.format.sampleRate }
    public var inputIOBufferDuration: TimeInterval { gate.currentTiming.ioBufferSeconds }
    public var inputNumberOfChannels: Int { gate.currentTiming.format.channels }
    public var inputLatency: TimeInterval { gate.currentTiming.latencySeconds }

    public var deviceOutputSampleRate: Double { 48_000 }
    public var outputIOBufferDuration: TimeInterval { 0.01 }
    public var outputNumberOfChannels: Int { 1 }
    public var outputLatency: TimeInterval { 0 }

    public var isInitialized: Bool { gate.isInitialized }

    public func initialize(with delegate: any LKRTCAudioDeviceDelegate) -> Bool {
        gate.initializeDevice(with: delegate)
    }

    public func terminateDevice() -> Bool {
        // R1 + R3: atomic retire + async handoff to fan-out reclaimer (never enters fan-out synchronously).
        gate.retireSynchronously()
        if let owner = fanOut {
            owner.retireAsync(self)
        } else {
            retireAndDetach(synchronouslyReconcileSink: false, retainUntilReclaimed: nil)
        }
        return true
    }

    public var isPlayoutInitialized: Bool { false }
    public func initializePlayout() -> Bool { true }
    public var isPlaying: Bool { false }
    public func startPlayout() -> Bool { true }
    public func stopPlayout() -> Bool { true }

    public var isRecordingInitialized: Bool { gate.isRecordingInitialized }
    public func initializeRecording() -> Bool { gate.initializeRecording() }
    public var isRecording: Bool { gate.isRecording }

    public func startRecording() -> Bool {
        let prep = gate.beginStartRecording()
        guard prep.ok, let rawDelegate = prep.delegate else { return false }
        notifyInputTransitionSynchronously(delegate: rawDelegate)
        gate.commitStartRecording(startGeneration: prep.startGeneration)
        fanOut?.reconcileSinkAsync()
        return true
    }

    public func stopRecording() -> Bool {
        gate.stopRecording()
        fanOut?.reconcileSinkAsync()
        return true
    }
}
