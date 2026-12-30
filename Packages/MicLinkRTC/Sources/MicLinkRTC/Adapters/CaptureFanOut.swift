// SPDX-License-Identifier: MIT

import AudioToolbox
import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

/// Preallocated real-time consumer slot inside `CaptureFanOut`.
/// All mutations to `deliverBlock`, `expectedSampleRate`, and `expectedChannels`
/// happen strictly on control threads while `lease` is inactive and quiescent.
final class CaptureFanOutSlot: @unchecked Sendable {
    private static let timestampFlags = AudioTimeStampFlags(
        rawValue: AudioTimeStampFlags.hostTimeValid.rawValue | AudioTimeStampFlags.sampleTimeValid.rawValue
    )

    let lease = RTQuiescableLease()
    let deliveredCallbacks = RTAtomicInt64(0)
    let deliveredFrames = RTAtomicInt64(0)
    let formatMismatchCallbacks = RTAtomicInt64(0)
    private let sampleTimeCounter = RTAtomicInt64(0)
    #if DEBUG
    private let debugDeliveryAccounting: CaptureDebugDeliveryAccounting
    #endif
    /// Serializes control-thread slot ownership & mutation; NEVER acquired on the audio thread.
    private let ownershipLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    #if DEBUG
    init(debugDeliveryAccounting: CaptureDebugDeliveryAccounting = CaptureDebugDeliveryAccounting.shared) {
        self.debugDeliveryAccounting = debugDeliveryAccounting
    }
    #else
    init() {}
    #endif

    // Mutated ONLY on control threads holding `ownershipLock` while `lease` is inactive & quiescent.
    var deliverBlock: LKRTCAudioDeviceDeliverRecordedDataBlock?
    var gateWordPointer: UnsafeMutablePointer<Int64>?
    var gateAdmittedPointer: UnsafeMutablePointer<Int32>?
    var linkAuthWordPointer: UnsafeMutablePointer<Int64>?
    var linkAuthAdmittedPointer: UnsafeMutablePointer<Int32>?
    var ownerDeliveredCallbacksPointer: UnsafeMutablePointer<Int64>?
    var ownerDeliveredFramesPointer: UnsafeMutablePointer<Int64>?
    var ownerFormatMismatchPointer: UnsafeMutablePointer<Int64>?
    var expectedSampleRate: Double = 48_000
    var expectedChannels: Int = 1
    /// Optional deterministic test hook run between buffer build and pre-delivery full-word recheck.
    /// Mutated strictly while quiescent under `ownershipLock`; nil in production (zero allocation).
    var testingHookBeforeDeliveryRecheck: (@Sendable () -> Void)?

    var currentOwnershipGeneration: UInt64 {
        ownershipLock.withLock { $0 }
    }

    /// Claims ownership of a quiescent slot and returns the fresh ownership generation token.
    func claimOwnership() -> UInt64 {
        ownershipLock.withLock { gen in
            lease.deactivateAndQuiesce()
            self.deliverBlock = nil
            self.gateWordPointer = nil
            self.gateAdmittedPointer = nil
            self.linkAuthWordPointer = nil
            self.linkAuthAdmittedPointer = nil
            self.ownerDeliveredCallbacksPointer = nil
            self.ownerDeliveredFramesPointer = nil
            self.ownerFormatMismatchPointer = nil
            self.testingHookBeforeDeliveryRecheck = nil
            gen &+= 1
            return gen
        }
    }

    @discardableResult
    func configureQuiescent(
        ownerGeneration: UInt64,
        deliverBlock: LKRTCAudioDeviceDeliverRecordedDataBlock?,
        gateWordPointer: UnsafeMutablePointer<Int64>?,
        gateAdmittedPointer: UnsafeMutablePointer<Int32>? = nil,
        linkAuthWordPointer: UnsafeMutablePointer<Int64>? = nil,
        linkAuthAdmittedPointer: UnsafeMutablePointer<Int32>? = nil,
        deliveredCallbacksPointer: UnsafeMutablePointer<Int64>? = nil,
        deliveredFramesPointer: UnsafeMutablePointer<Int64>? = nil,
        formatMismatchPointer: UnsafeMutablePointer<Int64>? = nil,
        format: PCMFormat
    ) -> Bool {
        ownershipLock.withLockUnchecked { gen in
            guard gen == ownerGeneration else { return false }
            lease.deactivateAndQuiesce()
            self.deliverBlock = deliverBlock
            self.gateWordPointer = gateWordPointer
            self.gateAdmittedPointer = gateAdmittedPointer
            self.linkAuthWordPointer = linkAuthWordPointer
            self.linkAuthAdmittedPointer = linkAuthAdmittedPointer
            self.ownerDeliveredCallbacksPointer = deliveredCallbacksPointer
            self.ownerDeliveredFramesPointer = deliveredFramesPointer
            self.ownerFormatMismatchPointer = formatMismatchPointer
            self.expectedSampleRate = format.sampleRate
            self.expectedChannels = format.channels
            return true
        }
    }

    @discardableResult
    func setLinkAuthPointersQuiescent(
        ownerGeneration: UInt64,
        linkAuthWordPointer: UnsafeMutablePointer<Int64>?,
        linkAuthAdmittedPointer: UnsafeMutablePointer<Int32>?
    ) -> Bool {
        ownershipLock.withLockUnchecked { gen in
            guard gen == ownerGeneration else { return false }
            lease.deactivateAndQuiesce()
            self.linkAuthWordPointer = linkAuthWordPointer
            self.linkAuthAdmittedPointer = linkAuthAdmittedPointer
            return true
        }
    }

    @discardableResult
    func setTestingHookBeforeDeliveryRecheckQuiescent(
        ownerGeneration: UInt64,
        hook: (@Sendable () -> Void)?
    ) -> Bool {
        ownershipLock.withLockUnchecked { gen in
            guard gen == ownerGeneration else { return false }
            let wasActive = lease.isActive
            lease.deactivateAndQuiesce()
            self.testingHookBeforeDeliveryRecheck = hook
            if wasActive {
                lease.activate()
            }
            return true
        }
    }

    @discardableResult
    func updateFormatQuiescent(
        ownerGeneration: UInt64,
        format: PCMFormat
    ) -> Bool {
        ownershipLock.withLock { gen in
            guard gen == ownerGeneration else { return false }
            lease.deactivateAndQuiesce()
            self.expectedSampleRate = format.sampleRate
            self.expectedChannels = format.channels
            return true
        }
    }

    @discardableResult
    func activateLease(ownerGeneration: UInt64) -> Bool {
        ownershipLock.withLock { gen in
            guard gen == ownerGeneration else { return false }
            lease.activate()
            return true
        }
    }

    func deactivateAndQuiesceLease(ownerGeneration: UInt64) {
        ownershipLock.withLock { gen in
            guard gen == ownerGeneration else { return }
            lease.deactivateAndQuiesce()
        }
    }

    /// Waits for any in-flight real-time callback to exit without permanently deactivating the lease
    /// (used when `LinkAudioAuthorization` has already closed its atomic bit so capture can resume
    /// immediately once authorization reopens).
    func drainInFlightCallbacks(ownerGeneration: UInt64) {
        ownershipLock.withLock { gen in
            guard gen == ownerGeneration else { return }
            let wasActive = lease.isActive
            lease.deactivateAndQuiesce()
            if wasActive {
                lease.activate()
            }
        }
    }

    /// Quiesces in-flight callbacks, clears the delivery callback, and advances the ownership
    /// generation atomically so no further stale mutations using `ownerGeneration` can succeed.
    @discardableResult
    func releaseAndClearQuiescent(ownerGeneration: UInt64) -> Bool {
        ownershipLock.withLock { gen in
            guard gen == ownerGeneration else { return false }
            lease.deactivateAndQuiesce()
            self.deliverBlock = nil
            self.gateWordPointer = nil
            self.gateAdmittedPointer = nil
            self.linkAuthWordPointer = nil
            self.linkAuthAdmittedPointer = nil
            self.ownerDeliveredCallbacksPointer = nil
            self.ownerDeliveredFramesPointer = nil
            self.ownerFormatMismatchPointer = nil
            self.testingHookBeforeDeliveryRecheck = nil
            gen &+= 1
            return true
        }
    }

    /// Unconditional teardown used strictly by `CaptureFanOut.deinit`.
    func clearUnconditionallyQuiescent() {
        ownershipLock.withLock { gen in
            lease.deactivateAndQuiesce()
            self.deliverBlock = nil
            self.gateWordPointer = nil
            self.gateAdmittedPointer = nil
            self.linkAuthWordPointer = nil
            self.linkAuthAdmittedPointer = nil
            self.ownerDeliveredCallbacksPointer = nil
            self.ownerDeliveredFramesPointer = nil
            self.ownerFormatMismatchPointer = nil
            self.testingHookBeforeDeliveryRecheck = nil
            gen &+= 1
        }
    }

    /// Real-time audio IO thread entry point.
    /// Zero locks, zero heap allocations, zero logging, zero waiting, zero actor hops.
    ///
    /// Reads both full 64-bit gate words (generation/epoch + open bit) BEFORE building the buffer,
    /// publishes active delivery via lock-free Dekker barriers, and re-reads BOTH full 64-bit words
    /// DIRECTLY BEFORE delivery so any concurrent revocation or ABA epoch change aborts delivery
    /// and any delivery already admitted is waited for (bounded) on the control side before revocation
    /// is declared complete.
    @inline(__always)
    func tryDeliverOnAudioThread(
        samples: UnsafePointer<Int16>,
        frames: Int,
        format: PCMFormat,
        hostTime: UInt64
    ) {
        guard lease.tryEnter() else { return }
        defer { lease.exit() }

        // 1. Read FULL 64-bit gate words before building the buffer.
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

        // 2. Publish active delivery section BEFORE re-reading the full gate words (Dekker ordering
        //    with control-side revocation: word store -> read admittedDeliveries).
        let gateAdmPtr = gateAdmittedPointer
        let authAdmPtr = linkAuthAdmittedPointer
        if let gateAdmPtr { OSAtomicAdd32Barrier(1, gateAdmPtr) }
        if let authAdmPtr { OSAtomicAdd32Barrier(1, authAdmPtr) }
        defer {
            if let authAdmPtr { OSAtomicAdd32Barrier(-1, authAdmPtr) }
            if let gateAdmPtr { OSAtomicAdd32Barrier(-1, gateAdmPtr) }
        }

        // 3. Re-read BOTH full 64-bit gate words DIRECTLY BEFORE delivery.
        let gateWordAfter = OSAtomicAdd64Barrier(0, gatePtr)
        guard gateWordAfter == gateWordBefore else { return }
        if let authPtr {
            let authWordAfter = OSAtomicAdd64Barrier(0, authPtr)
            guard authWordAfter == authWordBefore else { return }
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
/// two isolated `CaptureDeviceAdapter` instances (incumbent A and candidate B).
///
/// The app owns the capture unit; `CaptureFanOut` never starts or stops `stream`.
/// It installs/detaches one preallocated `CaptureSink` closure and forwards `StreamEvent`
/// notifications to each adapter on WebRTC's ADM thread before enabling callbacks.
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

    /// Serializes `stream.replaceSink(...)` transitions off WebRTC's ADM thread to avoid lock inversion.
    private let sinkControlQueue = DispatchQueue(label: "MicLinkRTC.CaptureFanOut.sink")

    private enum SlotOccupancy {
        case free
        case reserving(UInt64)
        case occupied(CaptureDeviceAdapter, UInt64)
        case retiring(CaptureDeviceAdapter, UInt64)

        var activeAdapter: CaptureDeviceAdapter? {
            if case .occupied(let adapter, _) = self { return adapter }
            return nil
        }
    }

    private struct State {
        var streamVersion: UInt64 = 1
        var timing: StreamTiming
        var streamActive: Bool
        var slot0Occupancy: SlotOccupancy = .free
        var slot1Occupancy: SlotOccupancy = .free
        var sinkInstalled: Bool = false
    }

    private let stateLock: OSAllocatedUnfairLock<State>
    private var preallocatedSink: CaptureSink?

    /// Optional testing suspension hook run inside `attach` AFTER `bindToFanOutSlot` and BEFORE
    /// publishing `.occupied`.
    internal var testingHookAfterBindBeforePublish: (@Sendable () -> Void)?
    /// Optional testing suspension hook run inside `handleStreamEvent(.willStart)` between Phase 1 and Phase 3.
    internal var testingHookMidStreamRestart: (@Sendable () -> Void)?

    /// Creates a fan-out attached to an `AudioCaptureStream`.
    /// When `assumeStreamInitiallyActive` is nil, defaults to `stream.state == .running`.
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

    /// Creates a standalone fan-out for direct synthetic audio injection (without an `AudioCaptureStream`).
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
        slot0.clearUnconditionallyQuiescent()
        slot1.clearUnconditionallyQuiescent()
        if let stream {
            stream.onStreamEvent = nil
            stream.replaceSink(nil)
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

    /// Direct real-time delivery hook (same lock-free, allocation-free path as the installed `CaptureSink`).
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

    public var currentTiming: StreamTiming {
        stateLock.withLock { $0.timing }
    }

    public var isStreamActive: Bool {
        stateLock.withLock { $0.streamActive }
    }

    public var attachedConsumerCount: Int {
        stateLock.withLock {
            ($0.slot0Occupancy.activeAdapter != nil ? 1 : 0)
                + ($0.slot1Occupancy.activeAdapter != nil ? 1 : 0)
        }
    }

    /// Creates and attaches a new isolated `CaptureDeviceAdapter` (up to `maxConsumers == 2`).
    /// Returns nil if both slots are already occupied or retiring.
    public func makeAdapter() -> CaptureDeviceAdapter? {
        let adapter = CaptureDeviceAdapter(fanOut: self)
        guard attach(adapter) != nil else { return nil }
        return adapter
    }

    /// Attaches an adapter into a free preallocated slot (0 or 1), binding the slot BEFORE
    /// publishing occupancy and reconciling against a versioned stream snapshot.
    internal func attach(_ adapter: CaptureDeviceAdapter) -> (slotIndex: Int, slot: CaptureFanOutSlot, ownershipGeneration: UInt64, timing: StreamTiming, streamActive: Bool)? {
        enum ReserveResult {
            case alreadyOccupied(Int, CaptureFanOutSlot, UInt64, StreamTiming, Bool)
            case reserved(Int, CaptureFanOutSlot, UInt64, UInt64, StreamTiming, Bool)
            case full
        }

        let reserve: ReserveResult = stateLock.withLock { state in
            if case .occupied(let existing, let gen) = state.slot0Occupancy, existing === adapter {
                return .alreadyOccupied(0, slot0, gen, state.timing, state.streamActive)
            }
            if case .occupied(let existing, let gen) = state.slot1Occupancy, existing === adapter {
                return .alreadyOccupied(1, slot1, gen, state.timing, state.streamActive)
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
        case .alreadyOccupied(let index, let slot, let gen, let timing, let active):
            return (index, slot, gen, timing, active)
        case .reserved(let index, let slot, let gen, let initialVersion, let initialTiming, let initialActive):
            // 1. Bind the slot BEFORE publishing occupancy so no stream event can race ahead of bindSlot.
            adapter.bindToFanOutSlot(
                index: index,
                slot: slot,
                ownershipGeneration: gen,
                timing: initialTiming,
                streamActive: initialActive,
                streamVersion: initialVersion
            )

            // Optional test suspension point while slot is bound but not yet published as `.occupied`.
            testingHookAfterBindBeforePublish?()

            // 2. Publish `.occupied` and capture the current versioned stream snapshot.
            let postSnapshot: (version: UInt64, timing: StreamTiming, active: Bool) = stateLock.withLock { state in
                if index == 0, case .reserving(let rGen) = state.slot0Occupancy, rGen == gen {
                    state.slot0Occupancy = .occupied(adapter, gen)
                } else if index == 1, case .reserving(let rGen) = state.slot1Occupancy, rGen == gen {
                    state.slot1Occupancy = .occupied(adapter, gen)
                }
                return (state.streamVersion, state.timing, state.streamActive)
            }

            // 3. Reconcile if any stream event advanced `streamVersion` while we were binding!
            //    Because every adapter stream mutation checks `streamVersion >= appliedStreamVersion`,
            //    this reconcile can NEVER overwrite a newer event that arrived after publication.
            if postSnapshot.version != initialVersion {
                adapter.reconcileStreamSnapshot(
                    timing: postSnapshot.timing,
                    streamActive: postSnapshot.active,
                    streamVersion: postSnapshot.version
                )
            }
            return (index, slot, gen, postSnapshot.timing, postSnapshot.active)
        }
    }

    /// Detaches an adapter: transitions its slot to `.retiring`, atomically invalidates the adapter's
    /// slot reference, quiesces and clears the slot (advancing ownership generation), and ONLY THEN
    /// publishes the slot as `.free`.
    internal func detach(_ adapter: CaptureDeviceAdapter, synchronouslyReconcileSink: Bool = true) {
        let retiring: (slotIndex: Int, slot: CaptureFanOutSlot, gen: UInt64)? = stateLock.withLock { state in
            if case .occupied(let existing, let gen) = state.slot0Occupancy, existing === adapter {
                state.slot0Occupancy = .retiring(adapter, gen)
                return (0, slot0, gen)
            }
            if case .occupied(let existing, let gen) = state.slot1Occupancy, existing === adapter {
                state.slot1Occupancy = .retiring(adapter, gen)
                return (1, slot1, gen)
            }
            return nil
        }

        // Invalidate the adapter's own reference atomically regardless of whether we won the transition.
        let stolen = adapter.invalidateSlotReferenceAtomically()

        if let retiring {
            // Quiesce and clear BEFORE publishing the slot as free!
            _ = retiring.slot.releaseAndClearQuiescent(ownerGeneration: retiring.gen)
            stateLock.withLock { state in
                if retiring.slotIndex == 0,
                   case .retiring(let existing, let gen) = state.slot0Occupancy,
                   existing === adapter, gen == retiring.gen {
                    state.slot0Occupancy = .free
                } else if retiring.slotIndex == 1,
                          case .retiring(let existing, let gen) = state.slot1Occupancy,
                          existing === adapter, gen == retiring.gen {
                    state.slot1Occupancy = .free
                }
            }
        } else if let stolen {
            // Another thread already initiated retirement; calling releaseAndClearQuiescent with the
            // same generation waits on `ownershipLock` until retirement has fully quiesced and cleared.
            _ = stolen.slot.releaseAndClearQuiescent(ownerGeneration: stolen.generation)
        }

        if synchronouslyReconcileSink {
            reconcileSinkSynchronously()
        } else {
            reconcileSinkAsync()
        }
    }

    /// Called by an adapter when its WebRTC recording state changes (`startRecording` / `stopRecording`).
    /// Dispatches sink attachment/detachment onto `sinkControlQueue` so WebRTC's ADM thread never blocks
    /// on `AudioCaptureStream.replaceSink`.
    internal func reconcileSinkAsync() {
        guard stream != nil else { return }
        sinkControlQueue.async { [weak self] in
            self?.reconcileSinkOnControlQueue()
        }
    }

    /// Synchronously reconciles the capture sink from non-ADM control threads (e.g. `detach` / `deinit`).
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

    /// Handles `AudioCaptureStream.onStreamEvent` lifecycle and timing notifications.
    /// - `.willStop`: disables and quiesces all consumers before returning.
    /// - `.willStart(timing, onDevice:)`: quiesces old callbacks, updates timing, completes
    ///   `notifyAudioInputInterrupted` then `notifyAudioInputParametersChange` on WebRTC's ADM
    ///   thread for every initialized consumer, and only then re-enables eligible consumers.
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
            slot0.lease.deactivateAndQuiesce()
            slot1.lease.deactivateAndQuiesce()

        case .willStart(let timing, onDevice: _):
            // 1. Synchronously close gates & ensure old callbacks are quiescent before touching timing or notifying WebRTC.
            let (beginVersion, consumers): (UInt64, [CaptureDeviceAdapter]) = stateLock.withLock { state in
                state.streamVersion &+= 1
                state.streamActive = false
                state.timing = timing
                return (
                    state.streamVersion,
                    [state.slot0Occupancy.activeAdapter, state.slot1Occupancy.activeAdapter].compactMap { $0 }
                )
            }
            for consumer in consumers {
                _ = consumer.gate.closeAndAdvanceGenerationSynchronously()
            }
            slot0.lease.deactivateAndQuiesce()
            slot1.lease.deactivateAndQuiesce()

            // 2. Update timing and synchronously notify each consumer on WebRTC's ADM thread
            //    (holding NO locks or control queues during `dispatchSync` to guarantee deadlock freedom).
            var prepared: [(CaptureDeviceAdapter, UInt64)] = []
            prepared.reserveCapacity(consumers.count)
            for consumer in consumers {
                let gen = consumer.prepareForStreamWillStart(timing: timing, streamVersion: beginVersion)
                prepared.append((consumer, gen))
            }

            testingHookMidStreamRestart?()

            // 3. Re-enable stream delivery only AFTER every ADM notification has completed.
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
                    // Consumer published mid-restart: prepare ADM notification and complete with `endVersion`.
                    let gen = consumer.prepareForStreamWillStart(timing: timing, streamVersion: endVersion)
                    consumer.completeStreamDidStart(
                        timing: timing,
                        restartGeneration: gen,
                        streamVersion: endVersion
                    )
                }
            }
        }
    }
}
