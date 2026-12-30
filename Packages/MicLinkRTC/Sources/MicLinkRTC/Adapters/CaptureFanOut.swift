// SPDX-License-Identifier: MIT

import AudioToolbox
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

/// Preallocated real-time consumer slot inside `CaptureFanOut` (R1–R3).
///
/// Lifecycle: `.free` (reclaimed) -> `.installed` -> `.retired` (one atomic step, no lock/queue)
/// -> `.free` (cleared by `CaptureFanOut.reclaimQueue` strictly after `lease.inFlightCount == 0`).
final class CaptureFanOutSlot: @unchecked Sendable {
    private static let timestampFlags = AudioTimeStampFlags(
        rawValue: AudioTimeStampFlags.hostTimeValid.rawValue | AudioTimeStampFlags.sampleTimeValid.rawValue
    )

    let lease = RTQuiescableLease()
    let deliveredCallbacks = RTAtomicInt64(0)
    let deliveredFrames = RTAtomicInt64(0)
    let formatMismatchCallbacks = RTAtomicInt64(0)
    private let sampleTimeCounter = RTAtomicInt64(0)
    /// Atomic retired generation token (0 = not retired). Set without any lock or queue (R1).
    private let retiredGeneration = RTAtomicInt64(0)
    #if DEBUG
    private let debugDeliveryAccounting: CaptureDebugDeliveryAccounting
    #endif
    /// Short leaf lock protecting non-RT slot field mutations ONLY while `lease.inFlightCount == 0`.
    /// NEVER held across any wait.
    private let ownershipLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    #if DEBUG
    init(debugDeliveryAccounting: CaptureDebugDeliveryAccounting = CaptureDebugDeliveryAccounting.shared) {
        self.debugDeliveryAccounting = debugDeliveryAccounting
    }
    #else
    init() {}
    #endif

    // Mutated strictly under `ownershipLock` when `lease` is inactive and `lease.inFlightCount == 0`.
    var deliverBlock: LKRTCAudioDeviceDeliverRecordedDataBlock?
    var gateWordPointer: UnsafeMutablePointer<Int64>?
    var gateAdmittedPointer: UnsafeMutablePointer<Int32>?
    var linkAuthWordPointer: UnsafeMutablePointer<Int64>?
    var linkAuthAdmittedPointer: UnsafeMutablePointer<Int32>?
    var ownerDeliveredCallbacksPointer: UnsafeMutablePointer<Int64>?
    var ownerDeliveredFramesPointer: UnsafeMutablePointer<Int64>?
    var ownerFormatMismatchPointer: UnsafeMutablePointer<Int64>?
    var retainedGateAtomics: [AnyObject] = []
    var retainedLinkAuthAtomics: [AnyObject] = []
    var expectedSampleRate: Double = 48_000
    var expectedChannels: Int = 1
    var testingHookBeforeDeliveryRecheck: (@Sendable () -> Void)?
    var testingHookAfterFinalAuthReadBeforeDeliver: (@Sendable () -> Void)?

    var hasInFlightCallbacks: Bool { lease.inFlightCount > 0 }

    /// R1: One atomic retirement step (no lock, no queue, no wait).
    /// Immediately stops all future audio-thread entries into this slot.
    func retireAtomically(ownerGeneration: UInt64) {
        lease.deactivate()
        if ownerGeneration != 0 {
            retiredGeneration.store(Int64(bitPattern: ownerGeneration))
        }
    }

    func isRetired(ownerGeneration: UInt64) -> Bool {
        ownerGeneration != 0 && UInt64(bitPattern: retiredGeneration.load()) == ownerGeneration
    }

    private func resetFieldsLocked() {
        self.deliverBlock = nil
        self.gateWordPointer = nil
        self.gateAdmittedPointer = nil
        self.linkAuthWordPointer = nil
        self.linkAuthAdmittedPointer = nil
        self.ownerDeliveredCallbacksPointer = nil
        self.ownerDeliveredFramesPointer = nil
        self.ownerFormatMismatchPointer = nil
        self.retainedGateAtomics = []
        self.retainedLinkAuthAtomics = []
        self.testingHookBeforeDeliveryRecheck = nil
        self.testingHookAfterFinalAuthReadBeforeDeliver = nil
        retiredGeneration.store(0)
    }

    /// Claims ownership of a free, already-drained slot and returns a fresh generation token.
    /// Simplification 2: no unbounded wait during ownership claim; asserts the free-slot invariant.
    func claimOwnership() -> UInt64 {
        ownershipLock.withLock { gen in
            lease.deactivate()
            assert(lease.inFlightCount == 0, "Free CaptureFanOutSlot must be quiescent before claim")
            resetFieldsLocked()
            gen &+= 1
            return gen
        }
    }

    @discardableResult
    func configureIfQuiescent(
        ownerGeneration: UInt64,
        deliverBlock: LKRTCAudioDeviceDeliverRecordedDataBlock?,
        gateWordPointer: UnsafeMutablePointer<Int64>?,
        gateAdmittedPointer: UnsafeMutablePointer<Int32>? = nil,
        linkAuthWordPointer: UnsafeMutablePointer<Int64>? = nil,
        linkAuthAdmittedPointer: UnsafeMutablePointer<Int32>? = nil,
        deliveredCallbacksPointer: UnsafeMutablePointer<Int64>? = nil,
        deliveredFramesPointer: UnsafeMutablePointer<Int64>? = nil,
        formatMismatchPointer: UnsafeMutablePointer<Int64>? = nil,
        retainedGateAtomics: [AnyObject] = [],
        retainedLinkAuthAtomics: [AnyObject] = [],
        format: PCMFormat
    ) -> Bool {
        ownershipLock.withLockUnchecked { gen in
            guard gen == ownerGeneration, !isRetired(ownerGeneration: ownerGeneration) else { return false }
            lease.deactivate()
            guard lease.inFlightCount == 0 else { return false }
            self.deliverBlock = deliverBlock
            self.gateWordPointer = gateWordPointer
            self.gateAdmittedPointer = gateAdmittedPointer
            self.linkAuthWordPointer = linkAuthWordPointer
            self.linkAuthAdmittedPointer = linkAuthAdmittedPointer
            self.ownerDeliveredCallbacksPointer = deliveredCallbacksPointer
            self.ownerDeliveredFramesPointer = deliveredFramesPointer
            self.ownerFormatMismatchPointer = formatMismatchPointer
            self.retainedGateAtomics = retainedGateAtomics
            self.retainedLinkAuthAtomics = retainedLinkAuthAtomics
            self.expectedSampleRate = format.sampleRate
            self.expectedChannels = format.channels
            return true
        }
    }

    @discardableResult
    func setLinkAuthPointersIfQuiescent(
        ownerGeneration: UInt64,
        linkAuthWordPointer: UnsafeMutablePointer<Int64>?,
        linkAuthAdmittedPointer: UnsafeMutablePointer<Int32>?,
        retainedLinkAuthAtomics: [AnyObject] = []
    ) -> Bool {
        ownershipLock.withLockUnchecked { gen in
            guard gen == ownerGeneration, !isRetired(ownerGeneration: ownerGeneration) else { return false }
            let wasActive = lease.isActive
            lease.deactivate()
            guard lease.inFlightCount == 0 else { return false }
            self.linkAuthWordPointer = linkAuthWordPointer
            self.linkAuthAdmittedPointer = linkAuthAdmittedPointer
            self.retainedLinkAuthAtomics = retainedLinkAuthAtomics
            if wasActive && !isRetired(ownerGeneration: ownerGeneration) {
                lease.activate()
            }
            return true
        }
    }

    @discardableResult
    func setTestingHookIfQuiescent(
        ownerGeneration: UInt64,
        beforeRecheck: Bool,
        hook: (@Sendable () -> Void)?
    ) -> Bool {
        ownershipLock.withLockUnchecked { gen in
            guard gen == ownerGeneration, !isRetired(ownerGeneration: ownerGeneration) else { return false }
            let wasActive = lease.isActive
            lease.deactivate()
            guard lease.inFlightCount == 0 else { return false }
            if beforeRecheck {
                self.testingHookBeforeDeliveryRecheck = hook
            } else {
                self.testingHookAfterFinalAuthReadBeforeDeliver = hook
            }
            if wasActive && !isRetired(ownerGeneration: ownerGeneration) {
                lease.activate()
            }
            return true
        }
    }

    @discardableResult
    func updateFormatIfQuiescent(ownerGeneration: UInt64, format: PCMFormat) -> Bool {
        ownershipLock.withLock { gen in
            guard gen == ownerGeneration, !isRetired(ownerGeneration: ownerGeneration) else { return false }
            lease.deactivate()
            guard lease.inFlightCount == 0 else { return false }
            self.expectedSampleRate = format.sampleRate
            self.expectedChannels = format.channels
            return true
        }
    }

    @discardableResult
    func activateLease(ownerGeneration: UInt64) -> Bool {
        ownershipLock.withLock { gen in
            guard gen == ownerGeneration, !isRetired(ownerGeneration: ownerGeneration) else { return false }
            lease.activate()
            return true
        }
    }

    func deactivateLease(ownerGeneration: UInt64) {
        ownershipLock.withLock { gen in
            guard gen == ownerGeneration else { return }
            lease.deactivate()
        }
    }

    /// Single generation-checked, already-drained slot reset.
    /// MUST be called ONLY after `lease.inFlightCount == 0` (waiting happens OUTSIDE `ownershipLock`
    /// on `CaptureFanOut.reclaimQueue`).
    @discardableResult
    func clearAlreadyDrained(ownerGeneration: UInt64) -> Bool {
        ownershipLock.withLock { gen in
            guard gen == ownerGeneration, lease.inFlightCount == 0 else { return false }
            lease.deactivate()
            resetFieldsLocked()
            gen &+= 1
            return true
        }
    }

    /// Real-time audio IO thread entry point.
    /// Zero locks, zero heap allocations, zero logging, zero waiting, zero actor hops.
    @inline(__always)
    func tryDeliverOnAudioThread(
        samples: UnsafePointer<Int16>,
        frames: Int,
        format: PCMFormat,
        hostTime: UInt64
    ) {
        guard lease.tryEnter() else { return }
        defer { lease.exit() }

        guard let gatePtr = gateWordPointer else { return }
        let gateWordBefore = OSAtomicAdd64Barrier(0, gatePtr)
        guard (gateWordBefore & 1) != 0 else { return }

        let authPtr = linkAuthWordPointer
        let authWordBefore: Int64
        if let authPtr {
            authWordBefore = OSAtomicAdd64Barrier(0, authPtr)
            guard (authWordBefore & 1) != 0 else { return }
        } else {
            authWordBefore = 1
        }

        guard let deliver = deliverBlock else { return }
        guard format.channels == expectedChannels,
              format.sampleRate == expectedSampleRate,
              frames > 0,
              format.channels > 0 else {
            formatMismatchCallbacks.addAndFetch(1)
            if let ptr = ownerFormatMismatchPointer {
                OSAtomicAdd64Barrier(1, ptr)
            }
            return
        }

        let byteCount = frames &* format.channels &* MemoryLayout<Int16>.size
        guard byteCount > 0, byteCount <= Int(UInt32.max) else { return }

        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mHostTime = hostTime
        timestamp.mFlags = Self.timestampFlags

        var bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: UInt32(format.channels),
                mDataByteSize: UInt32(byteCount),
                mData: UnsafeMutableRawPointer(mutating: samples)
            )
        )

        if let hook = testingHookBeforeDeliveryRecheck {
            hook()
        }

        // Dekker ordering with control-side revocation: increment admitted counter before final word reads.
        let gateAdmPtr = gateAdmittedPointer
        let authAdmPtr = linkAuthAdmittedPointer
        if let gateAdmPtr { OSAtomicAdd32Barrier(1, gateAdmPtr) }
        if let authAdmPtr { OSAtomicAdd32Barrier(1, authAdmPtr) }
        defer {
            if let authAdmPtr { OSAtomicAdd32Barrier(-1, authAdmPtr) }
            if let gateAdmPtr { OSAtomicAdd32Barrier(-1, gateAdmPtr) }
        }

        let gateWordAfter = OSAtomicAdd64Barrier(0, gatePtr)
        guard gateWordAfter == gateWordBefore else { return }
        if let authPtr {
            let authWordAfter = OSAtomicAdd64Barrier(0, authPtr)
            guard authWordAfter == authWordBefore else { return }
        }

        if let postAuthHook = testingHookAfterFinalAuthReadBeforeDeliver {
            postAuthHook()
        }

        let samplePosition = sampleTimeCounter.addAndFetch(Int64(frames)) - Int64(frames)
        timestamp.mSampleTime = Double(samplePosition)

        _ = deliver(&flags, &timestamp, 0, UInt32(frames), &bufferList, nil, nil)
        #if DEBUG
        debugDeliveryAccounting.recordDeliveredMicPacket()
        #endif
        deliveredCallbacks.addAndFetch(1)
        deliveredFrames.addAndFetch(Int64(frames))
        if let cbPtr = ownerDeliveredCallbacksPointer {
            OSAtomicAdd64Barrier(1, cbPtr)
        }
        if let frPtr = ownerDeliveredFramesPointer {
            OSAtomicAdd64Barrier(Int64(frames), frPtr)
        }
    }
}

/// Preallocated 2-consumer real-time fan-out from one `AudioCaptureStream` to up to
/// two isolated `CaptureDeviceAdapter` instances (R1–R3).
///
/// - R1: Each slot transitions `.free` -> `.reserving` -> `.installed` -> `.retired` -> `.free`.
///   Retiring is one atomic step (no lock, no queue).
/// - R2: ONE serial background `reclaimQueue` per fan-out waits for retired callbacks without a
///   deadline and WITHOUT holding any lock or other queue, clears pointers, and frees the slot.
/// - R3: Audio callbacks and WebRTC's ADM thread never enter fan-out queues synchronously.
public final class CaptureFanOut: @unchecked Sendable {
    public static let maxConsumers = 2

    private let stream: (any AudioCaptureStream)?
    #if DEBUG
    private let debugDeliveryAccounting: CaptureDebugDeliveryAccounting
    #endif
    private let slot0: CaptureFanOutSlot
    private let slot1: CaptureFanOutSlot
    private let totalInputCallbacksCounter = RTAtomicInt64(0)
    private let totalInputFramesCounter = RTAtomicInt64(0)

    /// Serializes `stream.replaceSink(...)` transitions off WebRTC's ADM thread.
    private let sinkControlQueue = DispatchQueue(label: "MicLinkRTC.CaptureFanOut.sink")
    /// R2: ONE serial background reclaimer per fan-out (never holds locks while waiting for callbacks).
    private let reclaimQueue = DispatchQueue(label: "MicLinkRTC.CaptureFanOut.reclaim", qos: .utility)

    private enum SlotOccupancy {
        case free
        case reserving(UInt64)
        case installed(CaptureDeviceAdapter, UInt64)
        case retired(UInt64)

        var activeAdapter: CaptureDeviceAdapter? {
            if case .installed(let adapter, _) = self { return adapter }
            return nil
        }

        var isRetired: Bool {
            if case .retired = self { return true }
            return false
        }
    }

    private struct PendingReclaim: @unchecked Sendable {
        let slotIndex: Int
        let slot: CaptureFanOutSlot
        let ownerGeneration: UInt64
        let adapter: CaptureDeviceAdapter
        var retainedObjects: [AnyObject]
    }

    private struct State {
        var streamVersion: UInt64 = 1
        var timing: StreamTiming
        var streamActive: Bool
        var slot0Occupancy: SlotOccupancy = .free
        var slot1Occupancy: SlotOccupancy = .free
        var sinkInstalled: Bool = false
        var pendingReclaims: [PendingReclaim] = []
        var reclaimLoopRunning: Bool = false
    }

    private let stateLock: OSAllocatedUnfairLock<State>
    private var preallocatedSink: CaptureSink?

    internal var testingHookAfterBindBeforePublish: (@Sendable () -> Void)?
    internal var testingHookMidStreamRestart: (@Sendable () -> Void)?
    /// Invoked on `reclaimQueue` right before waiting on `slot.lease`.
    internal var testingHookOnReclaimWaitStart: (@Sendable () -> Void)?

    public init(
        stream: any AudioCaptureStream,
        assumeStreamInitiallyActive: Bool? = nil
    ) {
        let initialTiming = stream.timing
        let initialActive = assumeStreamInitiallyActive ?? (stream.state == .running)
        self.stream = stream
        #if DEBUG
        let accounting = CaptureDebugDeliveryAccounting.shared
        self.debugDeliveryAccounting = accounting
        self.slot0 = CaptureFanOutSlot(debugDeliveryAccounting: accounting)
        self.slot1 = CaptureFanOutSlot(debugDeliveryAccounting: accounting)
        #else
        self.slot0 = CaptureFanOutSlot()
        self.slot1 = CaptureFanOutSlot()
        #endif
        self.stateLock = OSAllocatedUnfairLock(initialState: State(
            timing: initialTiming,
            streamActive: initialActive
        ))
        self.preallocatedSink = makeSinkClosure()
        stream.onStreamEvent = { [weak self] event in
            self?.handleStreamEvent(event)
        }
    }

    public init(
        initialTiming: StreamTiming = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.01, latency: 0),
        initiallyActive: Bool = true
    ) {
        self.stream = nil
        #if DEBUG
        let accounting = CaptureDebugDeliveryAccounting.shared
        self.debugDeliveryAccounting = accounting
        self.slot0 = CaptureFanOutSlot(debugDeliveryAccounting: accounting)
        self.slot1 = CaptureFanOutSlot(debugDeliveryAccounting: accounting)
        #else
        self.slot0 = CaptureFanOutSlot()
        self.slot1 = CaptureFanOutSlot()
        #endif
        self.stateLock = OSAllocatedUnfairLock(initialState: State(
            timing: initialTiming,
            streamActive: initiallyActive
        ))
        self.preallocatedSink = makeSinkClosure()
    }

    deinit {
        slot0.lease.deactivate()
        slot1.lease.deactivate()
        if let stream {
            stream.onStreamEvent = nil
            stream.replaceSink(nil)
        }
        let s0 = slot0
        let s1 = slot1
        reclaimQueue.async {
            _ = s0.lease.deactivateAndQuiesce(timeoutNs: nil, isInterrupted: nil)
            _ = s1.lease.deactivateAndQuiesce(timeoutNs: nil, isInterrupted: nil)
        }
    }

    private func makeSinkClosure() -> CaptureSink {
        let s0 = slot0
        let s1 = slot1
        let cbCounter = totalInputCallbacksCounter
        let frCounter = totalInputFramesCounter
        return { samples, frames, format, hostTime in
            guard frames > 0, format.channels > 0 else { return }
            cbCounter.addAndFetch(1)
            frCounter.addAndFetch(Int64(frames))
            s0.tryDeliverOnAudioThread(samples: samples, frames: frames, format: format, hostTime: hostTime)
            s1.tryDeliverOnAudioThread(samples: samples, frames: frames, format: format, hostTime: hostTime)
        }
    }

    @inline(__always)
    public func deliver(
        samples: UnsafePointer<Int16>,
        frames: Int,
        format: PCMFormat,
        hostTime: UInt64
    ) {
        guard frames > 0, format.channels > 0 else { return }
        totalInputCallbacksCounter.addAndFetch(1)
        totalInputFramesCounter.addAndFetch(Int64(frames))
        slot0.tryDeliverOnAudioThread(samples: samples, frames: frames, format: format, hostTime: hostTime)
        slot1.tryDeliverOnAudioThread(samples: samples, frames: frames, format: format, hostTime: hostTime)
    }

    public var totalInputCallbacks: Int64 { totalInputCallbacksCounter.load() }
    public var totalInputFrames: Int64 { totalInputFramesCounter.load() }
    public var currentTiming: StreamTiming { stateLock.withLock { $0.timing } }
    public var isStreamActive: Bool { stateLock.withLock { $0.streamActive } }

    public var attachedConsumerCount: Int {
        stateLock.withLock {
            ($0.slot0Occupancy.activeAdapter != nil ? 1 : 0)
                + ($0.slot1Occupancy.activeAdapter != nil ? 1 : 0)
        }
    }

    internal var retiredSlotCountForTesting: Int {
        stateLock.withLock {
            ($0.slot0Occupancy.isRetired ? 1 : 0)
                + ($0.slot1Occupancy.isRetired ? 1 : 0)
        }
    }

    internal var abandonedSlotCountForTesting: Int { retiredSlotCountForTesting }

    internal func waitForReclaimForTesting() {
        reclaimQueue.sync {}
    }

    public func makeAdapter() -> CaptureDeviceAdapter? {
        let adapter = CaptureDeviceAdapter(fanOut: self)
        guard attach(adapter) != nil else { return nil }
        return adapter
    }

    /// Attaches an adapter into a free preallocated slot (0 or 1), binding the slot BEFORE
    /// publishing `.installed` and reconciling against a versioned stream snapshot.
    internal func attach(_ adapter: CaptureDeviceAdapter) -> (slotIndex: Int, slot: CaptureFanOutSlot, ownershipGeneration: UInt64, timing: StreamTiming, streamActive: Bool)? {
        enum ReserveResult {
            case alreadyInstalled(Int, CaptureFanOutSlot, UInt64, StreamTiming, Bool)
            case reserved(Int, CaptureFanOutSlot, UInt64, UInt64, StreamTiming, Bool)
            case full
        }

        let reserve: ReserveResult = stateLock.withLock { state in
            if case .installed(let existing, let gen) = state.slot0Occupancy, existing === adapter {
                return .alreadyInstalled(0, slot0, gen, state.timing, state.streamActive)
            }
            if case .installed(let existing, let gen) = state.slot1Occupancy, existing === adapter {
                return .alreadyInstalled(1, slot1, gen, state.timing, state.streamActive)
            }
            if case .free = state.slot0Occupancy {
                let gen = slot0.claimOwnership()
                state.slot0Occupancy = .reserving(gen)
                return .reserved(0, slot0, gen, state.streamVersion, state.timing, state.streamActive)
            }
            if case .free = state.slot1Occupancy {
                let gen = slot1.claimOwnership()
                state.slot1Occupancy = .reserving(gen)
                return .reserved(1, slot1, gen, state.streamVersion, state.timing, state.streamActive)
            }
            return .full
        }

        switch reserve {
        case .full:
            return nil
        case .alreadyInstalled(let index, let slot, let gen, let timing, let active):
            return (index, slot, gen, timing, active)
        case .reserved(let index, let slot, let gen, let initialVersion, let initialTiming, let initialActive):
            adapter.bindToFanOutSlot(
                index: index,
                slot: slot,
                ownershipGeneration: gen,
                timing: initialTiming,
                streamActive: initialActive,
                streamVersion: initialVersion
            )
            // route standalone revocation timeout through this fan-out's single retire operation.
            adapter.gate.setOnStandaloneRevocationTimeout { [weak self, weak adapter] in
                guard let self, let adapter else { return }
                self.retire(adapter, synchronouslyReconcileSink: false, retainUntilReclaimed: nil)
            }

            testingHookAfterBindBeforePublish?()

            let postSnapshot: (version: UInt64, timing: StreamTiming, active: Bool) = stateLock.withLock { state in
                if index == 0, case .reserving(let rGen) = state.slot0Occupancy, rGen == gen {
                    state.slot0Occupancy = .installed(adapter, gen)
                } else if index == 1, case .reserving(let rGen) = state.slot1Occupancy, rGen == gen {
                    state.slot1Occupancy = .installed(adapter, gen)
                }
                return (state.streamVersion, state.timing, state.streamActive)
            }

            if postSnapshot.version != initialVersion {
                if !adapter.reconcileStreamSnapshot(
                    timing: postSnapshot.timing,
                    streamActive: postSnapshot.active,
                    streamVersion: postSnapshot.version
                ) {
                    retire(adapter, synchronouslyReconcileSink: false, retainUntilReclaimed: nil)
                }
            }
            return (index, slot, gen, postSnapshot.timing, postSnapshot.active)
        }
    }

    /// Single retirement and background reclamation operation for all capture consumers (R1, R2,
    /// Simplifications 1 & 2).
    /// Never waits for callbacks on the caller's thread.
    internal func retire(
        _ adapter: CaptureDeviceAdapter,
        synchronouslyReconcileSink: Bool = true,
        retainUntilReclaimed: AnyObject? = nil
    ) {
        // R1: One atomic retirement step before touching any lock or queue.
        adapter.gate.retireSynchronously()

        enum RetireOutcome {
            case claimed(slotIndex: Int, slot: CaptureFanOutSlot, gen: UInt64)
            case alreadyRetired
        }

        let outcome: RetireOutcome = stateLock.withLockUnchecked { state in
            if case .installed(let existing, let gen) = state.slot0Occupancy, existing === adapter {
                slot0.retireAtomically(ownerGeneration: gen)
                state.slot0Occupancy = .retired(gen)
                return .claimed(slotIndex: 0, slot: slot0, gen: gen)
            }
            if case .installed(let existing, let gen) = state.slot1Occupancy, existing === adapter {
                slot1.retireAtomically(ownerGeneration: gen)
                state.slot1Occupancy = .retired(gen)
                return .claimed(slotIndex: 1, slot: slot1, gen: gen)
            }
            if let retainUntilReclaimed {
                // Already retired by another caller: keep `retainUntilReclaimed` alive with that
                // slot's pending reclaim entry (if still draining) without blocking any other slot.
                if let idx = state.pendingReclaims.firstIndex(where: { $0.adapter === adapter }) {
                    state.pendingReclaims[idx].retainedObjects.append(retainUntilReclaimed)
                }
            }
            return .alreadyRetired
        }

        if case .claimed(let slotIndex, let slot, let gen) = outcome {
            // Fast non-waiting path: if zero callbacks are in flight right now, clear immediately
            // without waiting and return the slot to `.free` so rapid reconnects never starve.
            if slot.clearAlreadyDrained(ownerGeneration: gen) {
                adapter.gate.finishReclamationAfterDrain()
                withExtendedLifetime(retainUntilReclaimed) {}
                stateLock.withLock { state in
                    if slotIndex == 0, case .retired(let g) = state.slot0Occupancy, g == gen {
                        state.slot0Occupancy = .free
                    } else if slotIndex == 1, case .retired(let g) = state.slot1Occupancy, g == gen {
                        state.slot1Occupancy = .free
                    }
                }
            } else {
                // R2 & at least one callback is in flight. Hand off to ONE serial
                // background `reclaimQueue` that polls all pending retired slots WITHOUT holding
                // any lock and WITHOUT head-of-line blocking healthy slots.
                let entry = PendingReclaim(
                    slotIndex: slotIndex,
                    slot: slot,
                    ownerGeneration: gen,
                    adapter: adapter,
                    retainedObjects: retainUntilReclaimed.map { [$0] } ?? []
                )
                let startLoop: Bool = stateLock.withLockUnchecked { state in
                    state.pendingReclaims.append(entry)
                    if state.reclaimLoopRunning {
                        return false
                    }
                    state.reclaimLoopRunning = true
                    return true
                }
                if startLoop {
                    reclaimQueue.async { [weak self] in
                        self?.runReclaimLoopOnReclaimQueue()
                    }
                }
            }
        }

        if synchronouslyReconcileSink {
            reconcileSinkSynchronously()
        } else {
            reconcileSinkAsync()
        }
    }

    /// R2 & ONE serial background reclaimer loop. Holds NO lock and NO other queue
    /// while waiting for callbacks to end, and reclaims every drained slot independently so a
    /// permanently stuck callback on slot 0 can NEVER block reclamation of slot 1.
    private func runReclaimLoopOnReclaimQueue() {
        var hookFired = false
        while true {
            let snapshot: [PendingReclaim] = stateLock.withLockUnchecked { state in
                if state.pendingReclaims.isEmpty {
                    state.reclaimLoopRunning = false
                    return []
                }
                return state.pendingReclaims
            }
            if snapshot.isEmpty { return }

            if !hookFired {
                hookFired = true
                testingHookOnReclaimWaitStart?()
            }

            var reclaimedKeys: [(slotIndex: Int, gen: UInt64)] = []
            for entry in snapshot {
                if entry.slot.clearAlreadyDrained(ownerGeneration: entry.ownerGeneration) {
                    entry.adapter.gate.finishReclamationAfterDrain()
                    reclaimedKeys.append((entry.slotIndex, entry.ownerGeneration))
                }
            }

            if !reclaimedKeys.isEmpty {
                var released: [AnyObject] = []
                let keepGoing: Bool = stateLock.withLockUnchecked { state in
                    for key in reclaimedKeys {
                        if let idx = state.pendingReclaims.firstIndex(where: {
                            $0.slotIndex == key.slotIndex && $0.ownerGeneration == key.gen
                        }) {
                            released.append(contentsOf: state.pendingReclaims[idx].retainedObjects)
                            state.pendingReclaims.remove(at: idx)
                        }
                        if key.slotIndex == 0, case .retired(let g) = state.slot0Occupancy, g == key.gen {
                            state.slot0Occupancy = .free
                        } else if key.slotIndex == 1, case .retired(let g) = state.slot1Occupancy, g == key.gen {
                            state.slot1Occupancy = .free
                        }
                    }
                    if state.pendingReclaims.isEmpty {
                        state.reclaimLoopRunning = false
                        return false
                    }
                    return true
                }
                withExtendedLifetime(released) {}
                reconcileSinkAsync()
                if !keepGoing { return }
            }

            // Sleep briefly outside all locks and outside all other queues.
            usleep(500)
        }
    }

    /// Async-only retirement used by WebRTC ADM thread (`terminateDevice()`) to uphold R3.
    /// Never enters `sinkControlQueue` or `reclaimQueue` synchronously; frees immediately only if
    /// already drained (zero wait), otherwise hands off to `reclaimQueue` asynchronously.
    internal func retireAsync(_ adapter: CaptureDeviceAdapter) {
        retire(adapter, synchronouslyReconcileSink: false, retainUntilReclaimed: nil)
    }

    internal func reconcileSinkAsync() {
        guard stream != nil else { return }
        sinkControlQueue.async { [weak self] in
            self?.reconcileSinkOnControlQueue()
        }
    }

    public func reconcileSinkSynchronously() {
        guard stream != nil else { return }
        sinkControlQueue.sync {
            self.reconcileSinkOnControlQueue()
        }
    }

    private func reconcileSinkOnControlQueue() {
        guard let stream else { return }
        let (shouldInstall, currentlyInstalled): (Bool, Bool) = stateLock.withLock { state in
            let wantsSink = (state.slot0Occupancy.activeAdapter?.wantsCaptureSink == true)
                || (state.slot1Occupancy.activeAdapter?.wantsCaptureSink == true)
            return (wantsSink, state.sinkInstalled)
        }
        if shouldInstall && !currentlyInstalled {
            stream.replaceSink(preallocatedSink)
            stateLock.withLock { $0.sinkInstalled = true }
        } else if !shouldInstall && currentlyInstalled {
            stream.replaceSink(nil)
            stateLock.withLock { $0.sinkInstalled = false }
        }
    }

    /// Handles `AudioCaptureStream.onStreamEvent` per R1–R3 & –5.
    /// Excludes retired slots completely and NEVER waits for callbacks.
    public func handleStreamEvent(_ event: StreamEvent) {
        switch event {
        case .willStop:
            let (stopVersion, consumers): (UInt64, [CaptureDeviceAdapter]) = stateLock.withLock { state in
                state.streamVersion &+= 1
                state.streamActive = false
                return (
                    state.streamVersion,
                    [state.slot0Occupancy.activeAdapter, state.slot1Occupancy.activeAdapter].compactMap { $0 }
                )
            }
            for consumer in consumers {
                consumer.handleStreamWillStop(streamVersion: stopVersion)
            }

        case .willStart(let timing, onDevice: _):
            // 1. Snapshot ONLY `.installed` consumers.
            let (beginVersion, consumers): (UInt64, [CaptureDeviceAdapter]) = stateLock.withLock { state in
                state.streamVersion &+= 1
                state.streamActive = false
                state.timing = timing
                return (
                    state.streamVersion,
                    [state.slot0Occupancy.activeAdapter, state.slot1Occupancy.activeAdapter].compactMap { $0 }
                )
            }

            // 2. Prepare each active consumer without waiting for callbacks (R2) and record explicit
            //    preparation status. Stalled preparation retires the stalled adapter rather
            //    than reopening with a stale format; stale versions are safely skipped.
            var prepared: [(CaptureDeviceAdapter, UInt64)] = []
            prepared.reserveCapacity(consumers.count)
            for consumer in consumers {
                let res = consumer.prepareForStreamWillStart(timing: timing, streamVersion: beginVersion)
                switch res.status {
                case .prepared:
                    prepared.append((consumer, res.restartGeneration))
                case .stalled:
                    retire(consumer, synchronouslyReconcileSink: false, retainUntilReclaimed: nil)
                case .staleOrRetired:
                    break
                }
            }

            testingHookMidStreamRestart?()

            // 3. Commit ONLY successfully prepared consumers after ADM notifications finish.
            let (endVersion, postConsumers): (UInt64, [CaptureDeviceAdapter]) = stateLock.withLock { state in
                state.streamVersion &+= 1
                state.streamActive = true
                return (
                    state.streamVersion,
                    [state.slot0Occupancy.activeAdapter, state.slot1Occupancy.activeAdapter].compactMap { $0 }
                )
            }
            for consumer in postConsumers {
                if let existing = prepared.first(where: { $0.0 === consumer }) {
                    consumer.completeStreamDidStart(
                        timing: timing,
                        restartGeneration: existing.1,
                        streamVersion: endVersion
                    )
                } else {
                    let res = consumer.prepareForStreamWillStart(timing: timing, streamVersion: endVersion)
                    switch res.status {
                    case .prepared:
                        consumer.completeStreamDidStart(
                            timing: timing,
                            restartGeneration: res.restartGeneration,
                            streamVersion: endVersion
                        )
                    case .stalled:
                        retire(consumer, synchronouslyReconcileSink: false, retainUntilReclaimed: nil)
                    case .staleOrRetired:
                        break
                    }
                }
            }
        }
    }
}
