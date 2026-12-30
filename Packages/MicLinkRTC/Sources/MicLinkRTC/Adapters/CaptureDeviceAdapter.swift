// SPDX-License-Identifier: MIT

import AudioToolbox
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

/// Isolated per-link sender `LKRTCAudioDevice` backed by one preallocated slot of `CaptureFanOut`
/// and controlled by one unified `CaptureAudioGate`.
///
/// Rules enforced:
/// - Never touches the capture unit or `AVAudioSession`; `startRecording`/`stopRecording` only attach/detach the sink.
/// - Starts gated closed (`isGateOpen == false`); microphone delivery stays disabled until opened.
/// - Reports actual `StreamTiming` properties (`sampleRate`, `channels`, `ioBufferSeconds`, `latencySeconds`).
/// - Serializes `notifyAudioInputInterrupted` then `notifyAudioInputParametersChange` on WebRTC's ADM thread
///   via `delegate.dispatchSync` BEFORE enabling callbacks.
/// - All gate transitions and slot/lease mutations serialize through `gate` (`CaptureAudioGate`);
///   the real-time audio callback only reads `gate`'s atomic open bit.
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
        if let released = gate.invalidateSlotReferenceAtomically() {
            _ = released.slot.releaseAndClearQuiescent(ownerGeneration: released.generation)
        }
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

    internal func reconcileStreamSnapshot(
        timing: StreamTiming,
        streamActive: Bool,
        streamVersion: UInt64
    ) {
        let phase1 = gate.reconcileStreamSnapshotPhase1(
            timing: timing,
            streamActive: streamActive,
            streamVersion: streamVersion
        )
        guard phase1.applied, streamActive, let rawDelegate = phase1.delegate else { return }
        let delegateBox = RTUncheckedSendable(rawDelegate)
        rawDelegate.dispatchSync { [weak self] in
            guard let self, self.gate.isActiveForADMNotification else { return }
            delegateBox.value.notifyAudioInputInterrupted()
            delegateBox.value.notifyAudioInputParametersChange()
            self.gate.recordADMNotifications()
        }
        gate.reconcileStreamSnapshotPhase2(
            timing: timing,
            restartGeneration: phase1.restartGeneration,
            streamVersion: streamVersion
        )
    }

    /// Atomically clears this adapter's slot ownership reference so no future call on a retiring
    /// adapter can touch a slot after ownership transfer.
    internal func invalidateSlotReferenceAtomically() -> (slot: CaptureFanOutSlot, generation: UInt64)? {
        gate.invalidateSlotReferenceAtomically()
    }

    /// True while this adapter is initialized and WebRTC has requested recording.
    internal var wantsCaptureSink: Bool {
        gate.wantsCaptureSink
    }

    // MARK: - Gate & lifecycle control (non-RT)

    public var isGateOpen: Bool {
        gate.isEffectivelyOpenForAudio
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

    /// Cumulative delivered audio callbacks owned by this adapter through teardown (never reset on detach).
    public var deliveredCallbacks: Int64 {
        gate.deliveredCallbacks
    }

    /// Cumulative delivered audio frames owned by this adapter through teardown (never reset on detach).
    public var deliveredFrames: Int64 {
        gate.deliveredFrames
    }

    /// Cumulative format-mismatch callbacks owned by this adapter through teardown (never reset on detach).
    public var formatMismatchCallbacks: Int64 {
        gate.formatMismatchCallbacks
    }

    public var notificationCounts: (interrupted: Int, parametersChanged: Int) {
        gate.notificationCounts
    }

    /// Synchronously opens or closes this consumer's microphone delivery gate.
    /// Closing (`false`) immediately clears the atomic gate, advances the generation, and
    /// returns only after any in-flight audio callback for this consumer has exited.
    public func setGate(_ open: Bool) {
        gate.setExternalGate(open)
    }

    /// Detaches this adapter from `CaptureFanOut` before closing/releasing its `LKRTCPeerConnection`.
    /// Disables the gate, quiesces any in-flight audio callbacks, atomically invalidates slot ownership,
    /// and prevents future `StreamEvent` notifications from dispatching into a tearing-down ADM.
    public func detach() {
        gate.markDetached()
        if let owner = fanOut {
            owner.detach(self, synchronouslyReconcileSink: true)
        } else if let released = gate.invalidateSlotReferenceAtomically() {
            _ = released.slot.releaseAndClearQuiescent(ownerGeneration: released.generation)
        }
    }

    // MARK: - StreamEvent callbacks from CaptureFanOut

    internal func handleStreamWillStop(streamVersion: UInt64 = UInt64.max) {
        gate.handleStreamWillStop(streamVersion: streamVersion)
    }

    @discardableResult
    internal func prepareForStreamWillStart(timing: StreamTiming, streamVersion: UInt64 = UInt64.max) -> UInt64 {
        let prep = gate.prepareForStreamWillStart(timing: timing, streamVersion: streamVersion)

        guard let rawDelegate = prep.delegate else { return prep.restartGeneration }
        let delegateBox = RTUncheckedSendable(rawDelegate)
        // Run interruption then parameter change synchronously on WebRTC's ADM thread
        // while holding NO Swift locks or control queues.
        rawDelegate.dispatchSync { [weak self] in
            guard let self, self.gate.isActiveForADMNotification else { return }
            delegateBox.value.notifyAudioInputInterrupted()
            delegateBox.value.notifyAudioInputParametersChange()
            self.gate.recordADMNotifications()
        }
        return prep.restartGeneration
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

    // MARK: - LKRTCAudioDevice properties

    public var deviceInputSampleRate: Double {
        gate.currentTiming.format.sampleRate
    }

    public var inputIOBufferDuration: TimeInterval {
        gate.currentTiming.ioBufferSeconds
    }

    public var inputNumberOfChannels: Int {
        gate.currentTiming.format.channels
    }

    public var inputLatency: TimeInterval {
        gate.currentTiming.latencySeconds
    }

    public var deviceOutputSampleRate: Double { 48_000 }
    public var outputIOBufferDuration: TimeInterval { 0.01 }
    public var outputNumberOfChannels: Int { 1 }
    public var outputLatency: TimeInterval { 0 }

    public var isInitialized: Bool {
        gate.isInitialized
    }

    public func initialize(with delegate: any LKRTCAudioDeviceDelegate) -> Bool {
        gate.initializeDevice(with: delegate)
    }

    public func terminateDevice() -> Bool {
        gate.terminateDeviceState()
        // Quiesce, clear, invalidate ownership, and release the slot before returning to WebRTC.
        // Reconcile sink asynchronously (never block ADM thread on capture's control lock).
        if let owner = fanOut {
            owner.detach(self, synchronouslyReconcileSink: false)
        } else if let released = gate.invalidateSlotReferenceAtomically() {
            _ = released.slot.releaseAndClearQuiescent(ownerGeneration: released.generation)
        }
        return true
    }

    // Playout is unused on sender; return standard WebRTC audio-device defaults.
    public var isPlayoutInitialized: Bool { false }
    public func initializePlayout() -> Bool { true }
    public var isPlaying: Bool { false }
    public func startPlayout() -> Bool { true }
    public func stopPlayout() -> Bool { true }

    public var isRecordingInitialized: Bool {
        gate.isRecordingInitialized
    }

    public func initializeRecording() -> Bool {
        gate.initializeRecording()
    }

    public var isRecording: Bool {
        gate.isRecording
    }

    public func startRecording() -> Bool {
        let prep = gate.beginStartRecording()
        guard prep.ok, let rawDelegate = prep.delegate else { return false }
        let delegateBox = RTUncheckedSendable(rawDelegate)

        // We are on WebRTC's ADM thread (dispatchSync allows reentrancy).
        // Sync input parameters before allowing any audio callbacks to enter.
        rawDelegate.dispatchSync { [weak self] in
            guard let self, self.gate.isActiveForADMNotification else { return }
            delegateBox.value.notifyAudioInputInterrupted()
            delegateBox.value.notifyAudioInputParametersChange()
            self.gate.recordADMNotifications()
        }

        // Commit activation strictly on `gate`'s serial control queue against `startGeneration`.
        gate.commitStartRecording(startGeneration: prep.startGeneration)

        // Attach CaptureFanOut sink onto AudioCaptureStream off the ADM thread (never starts the capture unit).
        fanOut?.reconcileSinkAsync()
        return true
    }

    public func stopRecording() -> Bool {
        gate.stopRecording()
        // Detach sink off the ADM thread if no other recording consumer remains.
        fanOut?.reconcileSinkAsync()
        return true
    }
}
