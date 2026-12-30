// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

/// Single unified audio-delivery gate shared by `RTCLink` (boundary verification,
/// path/pair/ICE/DTLS uncertainty, close) and `CaptureDeviceAdapter` (recording start/stop,
/// stream restart, slot/lease lifecycle).
///
/// Design:
/// - **One packed 64-bit atomic word** `(generation << 1) | openBit`:
///   - Real-time audio callback ONLY reads bit 0 (`isOpenForAudioThread`), lock-free and allocation-free.
///   - Any uncertainty (path change, pair change, ICE/DTLS drop, recording stop, stream stop/restart,
///     explicit gate close, detach, or link close) synchronously clears bit 0 and advances `generation`
///     in one atomic CAS on the caller's thread — immediately stopping audio before any queue runs.
/// - **One serial control queue** (`controlQueue`):
///   - Serializes ALL control-side gate transitions, verification commits, and slot/lease mutations.
///   - Never computes "should activate" under a lock and activates after releasing it.
///   - Opening commits via atomic CAS against the exact expected `generation`; if any concurrent
///     uncertainty advanced `generation`, the CAS fails atomically and the gate stays closed.
public final class CaptureAudioGate: @unchecked Sendable {
    private static let logger = Logger(subsystem: "do.claude.skymic.rtc", category: "CaptureAudioGate")

    /// Packed atomic word: bits 63..1 = monotonic generation (starts at 1), bit 0 = open bit (0 = closed).
    private let word = RTAtomicInt64(1 << 1)
    /// Lock-free count of capture callbacks currently in their pre-check/admitted delivery section.
    private let admittedDeliveriesCounter = RTAtomicInt32(0)
    /// Cumulative number of revocations whose bounded control-side quiesce wait exceeded `quiesceTimeoutNs`.
    private let quiesceTimeoutCounter = RTAtomicInt64(0)
    /// Stores the generation for which boundary verification was last committed (0 = unverified).
    private let verifiedGenerationAtomic = RTAtomicInt64(0)
    /// Persistent cumulative per-adapter delivery counters owned through teardown (never reset on detach).
    private let deliveredCallbacksCounter = RTAtomicInt64(0)
    private let deliveredFramesCounter = RTAtomicInt64(0)
    private let formatMismatchCallbacksCounter = RTAtomicInt64(0)
    public let quiesceTimeoutNs: UInt64

    private struct ExternalGateIntentState {
        var latestIssuedSeq: UInt64 = 0
        var appliedSeq: UInt64 = 0
        var enabled: Bool
        var onQuiesceTimeout: (@Sendable (RevocationQuiesceResult) -> Void)?
    }

    private let controlQueue: DispatchQueue
    private let controlQueueKey = DispatchSpecificKey<UInt8>()
    /// Critical section protecting external gate intent, sequence, and synchronous close word.
    /// NEVER acquired on real-time audio threads.
    private let externalGateIntentLock: OSAllocatedUnfairLock<ExternalGateIntentState>

    // All mutable fields below are accessed STRICTLY on `controlQueue`.
    private var permanentlyClosed: Bool = false
    private var detached: Bool = false
    private var initialized: Bool = false
    private var recordingInitialized: Bool = false
    private var recording: Bool = false
    private var streamActive: Bool = false
    private var requiresBoundaryVerification: Bool
    private var boundaryVerified: Bool = false
    private var verifiedGeneration: UInt64 = 0

    private var timing: StreamTiming
    private var appliedStreamVersion: UInt64 = 0
    private var delegate: (any LKRTCAudioDeviceDelegate)?
    private var deliverBlock: LKRTCAudioDeviceDeliverRecordedDataBlock?
    private var slot: CaptureFanOutSlot?
    private var slotIndex: Int?
    private var slotOwnershipGeneration: UInt64 = 0
    private var linkAuthorization: LinkAudioAuthorization?
    private var onLinkedExternalGate: (@Sendable (Bool) -> Void)?
    private var interruptionNotificationCount: Int = 0
    private var parameterNotificationCount: Int = 0
    private var onReverificationNeeded: (@Sendable () -> Void)?

    // Optional deterministic testing hooks.
    internal var testingHookBeforeOpenCommit: (@Sendable (UInt64) -> Void)?
    internal var testingHookBeforeApplyingExternalGate: (@Sendable (UInt64, Bool) -> Void)?

    public init(
        label: String = "MicLinkRTC.CaptureAudioGate.control",
        requiresBoundaryVerification: Bool = false,
        externalGateEnabled: Bool = false,
        quiesceTimeoutNs: UInt64 = LinkAudioAuthorization.defaultRevocationQuiesceTimeoutNs,
        onQuiesceTimeout: (@Sendable (RevocationQuiesceResult) -> Void)? = nil,
        initialTiming: StreamTiming = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.01, latency: 0)
    ) {
        self.quiesceTimeoutNs = quiesceTimeoutNs
        self.controlQueue = DispatchQueue(label: label)
        self.controlQueue.setSpecific(key: controlQueueKey, value: 1)
        self.requiresBoundaryVerification = requiresBoundaryVerification
        self.externalGateIntentLock = OSAllocatedUnfairLock(initialState: ExternalGateIntentState(
            enabled: externalGateEnabled,
            onQuiesceTimeout: onQuiesceTimeout
        ))
        self.timing = initialTiming
    }

    // MARK: - Lock-free atomic accessors (safe from real-time audio thread & any thread)

    /// Pointer read-only-inspected by `CaptureFanOutSlot.tryDeliverOnAudioThread`.
    internal var atomicWordPointer: UnsafeMutablePointer<Int64> {
        word.rawStoragePointer
    }

    internal var admittedDeliveriesPointer: UnsafeMutablePointer<Int32> {
        admittedDeliveriesCounter.rawStoragePointer
    }

    public var admittedDeliveriesCount: Int32 {
        admittedDeliveriesCounter.load()
    }

    public var quiesceTimeoutCount: Int64 {
        quiesceTimeoutCounter.load()
    }

    /// Control-side bounded wait for already-admitted capture deliveries to exit (never called on audio thread).
    @discardableResult
    public func waitForAdmittedDeliveriesToEnd(timeoutNs: UInt64? = nil) -> RevocationQuiesceResult {
        let boundNs = timeoutNs ?? quiesceTimeoutNs
        let startNs = DispatchTime.now().uptimeNanoseconds
        var spins: UInt32 = 0
        while true {
            let remaining = admittedDeliveriesCounter.load()
            if remaining <= 0 {
                let waited = DispatchTime.now().uptimeNanoseconds &- startNs
                return RevocationQuiesceResult(
                    completed: true,
                    exceededTimeout: false,
                    waitedNs: waited,
                    remainingAdmitted: 0
                )
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds &- startNs
            if elapsed >= boundNs {
                quiesceTimeoutCounter.addAndFetch(1)
                let result = RevocationQuiesceResult(
                    completed: false,
                    exceededTimeout: true,
                    waitedNs: elapsed,
                    remainingAdmitted: remaining
                )
                Self.logger.error(
                    "CaptureAudioGate quiesce bound exceeded: waitedMs=\(Double(elapsed) / 1_000_000.0, privacy: .public) remaining=\(remaining, privacy: .public)"
                )
                let reporter = externalGateIntentLock.withLock { $0.onQuiesceTimeout }
                reporter?(result)
                return result
            }
            spins &+= 1
            if spins < 64 {
                sched_yield()
            } else {
                usleep(100)
            }
        }
    }

    internal var deliveredCallbacksPointer: UnsafeMutablePointer<Int64> {
        deliveredCallbacksCounter.rawStoragePointer
    }

    internal var deliveredFramesPointer: UnsafeMutablePointer<Int64> {
        deliveredFramesCounter.rawStoragePointer
    }

    internal var formatMismatchCallbacksPointer: UnsafeMutablePointer<Int64> {
        formatMismatchCallbacksCounter.rawStoragePointer
    }

    public var deliveredCallbacks: Int64 { deliveredCallbacksCounter.load() }
    public var deliveredFrames: Int64 { deliveredFramesCounter.load() }
    public var formatMismatchCallbacks: Int64 { formatMismatchCallbacksCounter.load() }

    /// Lock-free, read-only open check used on the audio thread.
    @inline(__always)
    public var isOpenForAudioThread: Bool {
        (word.load() & 1) != 0
    }

    /// Effective audio-delivery readiness (adapter gate AND bound `LinkAudioAuthorization`, if any).
    internal var isEffectivelyOpenForAudio: Bool {
        guard (word.load() & 1) != 0 else { return false }
        if let auth = onControlQueue({ self.linkAuthorization }) {
            return auth.isOpen
        }
        return true
    }

    /// Current monotonic uncertainty/verification generation.
    public var currentGeneration: UInt64 {
        UInt64(bitPattern: word.load()) >> 1
    }

    /// True iff boundary verification holds for the CURRENT generation (immediately false on uncertainty).
    public var isBoundaryVerified: Bool {
        let curGen = currentGeneration
        let verGen = UInt64(bitPattern: verifiedGenerationAtomic.load())
        return verGen != 0 && verGen == curGen
    }

    /// True iff the gate is currently open for audio delivery (or, when no slot/recording exists
    /// on a receiver-only gate, boundary-verified and externally enabled for the current generation).
    public var isGateOpen: Bool {
        isOpenForAudioThread
    }

    /// Immediately and synchronously closes the atomic gate bit AND advances the generation on
    /// the caller's thread (zero blocking, zero queue hop).
    ///
    /// Every in-flight or queued activation or statistics result for any earlier generation is
    /// permanently invalidated the instant this returns.
    @discardableResult
    public func closeAndAdvanceGenerationSynchronously() -> UInt64 {
        closeAndAdvanceGenerationWithPriorVerification().generation
    }

    @discardableResult
    internal func closeAndAdvanceGenerationWithPriorVerification() -> (generation: UInt64, wasVerified: Bool) {
        while true {
            let cur = word.load()
            let curGen = UInt64(bitPattern: cur) >> 1
            let prevVer = UInt64(bitPattern: verifiedGenerationAtomic.load())
            let wasVerified = (prevVer != 0 && prevVer == curGen)
            let nextGen = curGen &+ 1
            let desired = Int64(bitPattern: nextGen << 1) // openBit = 0
            if word.compareExchange(expected: cur, desired: desired) {
                verifiedGenerationAtomic.store(0)
                return (nextGen, wasVerified)
            }
        }
    }

    // MARK: - Control queue execution helper

    private func onControlQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: controlQueueKey) != nil {
            return body()
        }
        return controlQueue.sync(execute: body)
    }

    private func ensureClosedAndQuiescedOnControlQueue() {
        _ = closeAndAdvanceGenerationSynchronously()
        if let slot = self.slot, self.slotOwnershipGeneration != 0 {
            slot.deactivateAndQuiesceLease(ownerGeneration: self.slotOwnershipGeneration)
        }
    }

    /// Binds an `RTCLink`'s `LinkAudioAuthorization` to this capture adapter so the real-time
    /// audio callback enforces the link's single authorization word directly.
    /// The adapter's own gate tracks local recording/stream lifecycle (`initialized && recording && streamActive`).
    internal func bindLinkAuthorization(
        _ authorization: LinkAudioAuthorization,
        onExternalGate: @escaping @Sendable (Bool) -> Void
    ) {
        onControlQueue {
            self.linkAuthorization = authorization
            self.onLinkedExternalGate = onExternalGate
            self.requiresBoundaryVerification = false
            self.externalGateIntentLock.withLock { intent in
                intent.latestIssuedSeq &+= 1
                intent.appliedSeq = intent.latestIssuedSeq
                intent.enabled = true
            }
            self.boundaryVerified = false
            self.verifiedGeneration = 0
            self.verifiedGenerationAtomic.store(0)
            if let slot = self.slot, self.slotOwnershipGeneration != 0 {
                _ = slot.setLinkAuthPointersQuiescent(
                    ownerGeneration: self.slotOwnershipGeneration,
                    linkAuthWordPointer: authorization.rawWordPointer,
                    linkAuthAdmittedPointer: authorization.rawAdmittedDeliveriesPointer
                )
            }
            if self.initialized && self.recording && self.streamActive && !self.detached && !self.permanentlyClosed {
                _ = self.tryCommitOpenOnControlQueue(expectedGeneration: self.currentGeneration)
            }
        }
    }

    internal func setTestingHookBeforeDeliveryRecheck(_ hook: (@Sendable () -> Void)?) {
        onControlQueue {
            if let slot = self.slot, self.slotOwnershipGeneration != 0 {
                _ = slot.setTestingHookBeforeDeliveryRecheckQuiescent(
                    ownerGeneration: self.slotOwnershipGeneration,
                    hook: hook
                )
            }
        }
    }

    /// Waits for any in-flight real-time callback to exit without permanently deactivating the slot lease.
    internal func drainInFlightCallbacksIfBound() {
        _ = waitForAdmittedDeliveriesToEnd()
        if let auth = onControlQueue({ self.linkAuthorization }) {
            _ = auth.waitForAdmittedDeliveriesToEnd()
        }
    }

    internal func configureForLink(
        requireExplicitGate: Bool,
        onReverificationNeeded: (@Sendable () -> Void)? = nil
    ) {
        _ = closeAndAdvanceGenerationSynchronously()
        onControlQueue {
            self.requiresBoundaryVerification = true
            self.externalGateIntentLock.withLock { intent in
                intent.latestIssuedSeq &+= 1
                intent.appliedSeq = intent.latestIssuedSeq
                intent.enabled = !requireExplicitGate
            }
            self.boundaryVerified = false
            self.verifiedGeneration = 0
            self.verifiedGenerationAtomic.store(0)
            self.onReverificationNeeded = onReverificationNeeded
            self.ensureClosedAndQuiescedOnControlQueue()
        }
    }

    /// Synchronously invalidates boundary verification and closes the gate on uncertainty
    /// (path change, candidate-pair change, ICE/DTLS drop).
    /// Returns the new generation and whether verification was previously active.
    @discardableResult
    internal func invalidateOnUncertainty(quiesceSynchronously: Bool = false) -> (generation: UInt64, wasVerified: Bool) {
        let (newGen, wasVerifiedAtomic) = closeAndAdvanceGenerationWithPriorVerification()
        if quiesceSynchronously {
            let wasOnQueue = onControlQueue { () -> Bool in
                let prev = self.boundaryVerified
                self.boundaryVerified = false
                self.verifiedGeneration = 0
                self.verifiedGenerationAtomic.store(0)
                self.ensureClosedAndQuiescedOnControlQueue()
                return prev
            }
            return (newGen, wasVerifiedAtomic || wasOnQueue)
        } else {
            // Non-blocking path for WebRTC signaling-thread / path callbacks:
            // atomic gate bit is ALREADY 0 and generation is ALREADY `newGen`!
            controlQueue.async { [weak self] in
                guard let self else { return }
                if self.verifiedGeneration < newGen {
                    self.boundaryVerified = false
                    self.verifiedGeneration = 0
                    if !self.isOpenForAudioThread, let slot = self.slot, self.slotOwnershipGeneration != 0 {
                        slot.deactivateAndQuiesceLease(ownerGeneration: self.slotOwnershipGeneration)
                    }
                }
            }
            return (newGen, wasVerifiedAtomic)
        }
    }

    /// Commits positive boundary verification for `evidenceGeneration`.
    /// Rejects stale evidence (`evidenceGeneration != currentGeneration`) or closed/detached state.
    /// Returns `(committed, newlyVerified)`.
    @discardableResult
    internal func commitBoundaryVerified(evidenceGeneration: UInt64) -> (committed: Bool, newlyVerified: Bool) {
        onControlQueue {
            guard !self.permanentlyClosed, !self.detached else {
                return (false, false)
            }
            guard self.currentGeneration == evidenceGeneration else {
                return (false, false)
            }
            let wasVerified = self.boundaryVerified && self.verifiedGeneration == evidenceGeneration
            self.boundaryVerified = true
            self.verifiedGeneration = evidenceGeneration
            self.verifiedGenerationAtomic.store(Int64(bitPattern: evidenceGeneration))

            // If a concurrent uncertainty arrived before we stored verifiedGenerationAtomic, roll back!
            guard self.currentGeneration == evidenceGeneration else {
                self.boundaryVerified = false
                self.verifiedGeneration = 0
                self.verifiedGenerationAtomic.store(0)
                return (false, false)
            }

            if !self.tryCommitOpenOnControlQueue(expectedGeneration: evidenceGeneration) {
                // Only roll back verification if generation actually changed concurrently;
                // if we simply aren't recording or externalGateEnabled is false yet, verification still holds!
                if self.currentGeneration != evidenceGeneration {
                    self.boundaryVerified = false
                    self.verifiedGeneration = 0
                    self.verifiedGenerationAtomic.store(0)
                    return (false, false)
                }
            }
            return (true, !wasVerified)
        }
    }

    /// Permanently closes this gate on link teardown. Cannot ever be reopened.
    internal func closePermanently() {
        externalGateIntentLock.withLock { intent in
            intent.latestIssuedSeq &+= 1
            intent.appliedSeq = intent.latestIssuedSeq
            intent.enabled = false
            _ = closeAndAdvanceGenerationSynchronously()
        }
        onControlQueue {
            self.permanentlyClosed = true
            self.boundaryVerified = false
            self.verifiedGeneration = 0
            self.verifiedGenerationAtomic.store(0)
            self.ensureClosedAndQuiescedOnControlQueue()
        }
    }

    /// External gate switch (`setGate(true/false)`):
    /// - Closing (`false`) sets intent (`enabled = false`), sequence, and the closed atomic word
    ///   in ONE critical section synchronously on the caller's thread.
    /// - Opening (`true`) is applied on `controlQueue` ONLY IF it is still the latest issued
    ///   request (`seq == latestIssuedSeq`). Any pending open issued before a close is dead.
    public func setExternalGate(_ open: Bool) {
        if let linkedHandler = onControlQueue({ self.onLinkedExternalGate }) {
            linkedHandler(open)
            return
        }

        let seq: UInt64 = externalGateIntentLock.withLock { intent in
            intent.latestIssuedSeq &+= 1
            let assigned = intent.latestIssuedSeq
            if !open {
                intent.enabled = false
                intent.appliedSeq = assigned
                _ = closeAndAdvanceGenerationSynchronously()
            }
            return assigned
        }

        testingHookBeforeApplyingExternalGate?(seq, open)

        onControlQueue {
            if !open {
                let stillLatest = self.externalGateIntentLock.withLock { $0.latestIssuedSeq == seq }
                _ = self.waitForAdmittedDeliveriesToEnd()
                if stillLatest {
                    self.ensureClosedAndQuiescedOnControlQueue()
                }
                return
            }

            guard !self.permanentlyClosed, !self.detached else { return }
            let applied: Bool = self.externalGateIntentLock.withLock { intent in
                guard seq == intent.latestIssuedSeq else {
                    // Pending open superseded by a close or newer request: dead!
                    return false
                }
                intent.appliedSeq = seq
                intent.enabled = true
                return true
            }
            guard applied else { return }
            _ = self.tryCommitOpenOnControlQueue(expectedGeneration: self.currentGeneration)
        }
    }

    internal var isExternalGateEnabledForTesting: Bool {
        externalGateIntentLock.withLock { $0.enabled }
    }

    // MARK: - CaptureFanOutSlot binding & CaptureDeviceAdapter lifecycle

    internal func bindSlot(
        index: Int,
        slot: CaptureFanOutSlot,
        ownershipGeneration: UInt64,
        timing: StreamTiming,
        streamActive: Bool,
        streamVersion: UInt64 = 1
    ) {
        onControlQueue {
            self.slotIndex = index
            self.slot = slot
            self.slotOwnershipGeneration = ownershipGeneration
            if streamVersion >= self.appliedStreamVersion {
                self.appliedStreamVersion = streamVersion
                self.timing = timing
                self.streamActive = streamActive
            }
        }
    }

    /// Reconciles a versioned stream snapshot observed after publishing slot occupancy.
    /// Returns a delegate if ADM must be notified off `controlQueue` before enabling delivery.
    internal func reconcileStreamSnapshotPhase1(
        timing: StreamTiming,
        streamActive: Bool,
        streamVersion: UInt64
    ) -> (delegate: (any LKRTCAudioDeviceDelegate)?, restartGeneration: UInt64, applied: Bool) {
        onControlQueue {
            guard streamVersion >= self.appliedStreamVersion else {
                return (nil, self.currentGeneration, false)
            }
            self.appliedStreamVersion = streamVersion
            self.timing = timing
            if !streamActive {
                self.streamActive = false
                self.ensureClosedAndQuiescedOnControlQueue()
                return (nil, self.currentGeneration, true)
            }
            let gen = self.closeAndAdvanceGenerationSynchronously()
            if let slot = self.slot, self.slotOwnershipGeneration != 0 {
                _ = slot.updateFormatQuiescent(ownerGeneration: self.slotOwnershipGeneration, format: timing.format)
            }
            if !self.detached, !self.permanentlyClosed, self.initialized, let delegate = self.delegate {
                self.streamActive = false
                return (delegate, gen, true)
            }
            self.streamActive = true
            return (nil, gen, true)
        }
    }

    internal func reconcileStreamSnapshotPhase2(
        timing: StreamTiming,
        restartGeneration: UInt64,
        streamVersion: UInt64
    ) {
        onControlQueue {
            guard streamVersion >= self.appliedStreamVersion else { return }
            self.appliedStreamVersion = streamVersion
            self.timing = timing
            self.streamActive = true
            guard !self.detached, !self.permanentlyClosed else { return }
            guard self.currentGeneration == restartGeneration else { return }
            _ = self.tryCommitOpenOnControlQueue(expectedGeneration: restartGeneration)
        }
    }

    internal var isStreamActiveForTesting: Bool {
        onControlQueue { self.streamActive }
    }

    internal func invalidateSlotReferenceAtomically() -> (slot: CaptureFanOutSlot, generation: UInt64)? {
        _ = closeAndAdvanceGenerationSynchronously()
        return onControlQueue {
            self.boundaryVerified = false
            self.verifiedGeneration = 0
            self.verifiedGenerationAtomic.store(0)
            _ = self.closeAndAdvanceGenerationSynchronously()
            guard let slot = self.slot, self.slotOwnershipGeneration != 0 else {
                self.slot = nil
                self.slotIndex = nil
                self.slotOwnershipGeneration = 0
                return nil
            }
            let gen = self.slotOwnershipGeneration
            self.slot = nil
            self.slotIndex = nil
            self.slotOwnershipGeneration = 0
            return (slot, gen)
        }
    }

    internal func markDetached() {
        externalGateIntentLock.withLock { intent in
            intent.latestIssuedSeq &+= 1
            intent.appliedSeq = intent.latestIssuedSeq
            intent.enabled = false
            _ = closeAndAdvanceGenerationSynchronously()
        }
        onControlQueue {
            self.detached = true
            self.boundaryVerified = false
            self.verifiedGeneration = 0
            self.verifiedGenerationAtomic.store(0)
            self.ensureClosedAndQuiescedOnControlQueue()
        }
    }

    internal var currentSlot: CaptureFanOutSlot? {
        onControlQueue { self.slot }
    }

    internal var currentTiming: StreamTiming {
        onControlQueue { self.timing }
    }

    internal var isInitialized: Bool {
        onControlQueue { self.initialized }
    }

    internal var isRecordingInitialized: Bool {
        onControlQueue { self.recordingInitialized }
    }

    internal var isRecording: Bool {
        onControlQueue { self.recording }
    }

    internal var wantsCaptureSink: Bool {
        onControlQueue { self.initialized && self.recording && !self.detached && !self.permanentlyClosed }
    }

    internal var notificationCounts: (interrupted: Int, parametersChanged: Int) {
        onControlQueue { (self.interruptionNotificationCount, self.parameterNotificationCount) }
    }

    internal func recordADMNotifications() {
        onControlQueue {
            self.interruptionNotificationCount += 1
            self.parameterNotificationCount += 1
        }
    }

    internal var isActiveForADMNotification: Bool {
        onControlQueue { self.initialized && !self.detached && !self.permanentlyClosed }
    }

    internal func initializeDevice(with delegate: any LKRTCAudioDeviceDelegate) -> Bool {
        onControlQueue {
            guard !self.detached, !self.permanentlyClosed else { return false }
            self.delegate = delegate
            self.deliverBlock = delegate.deliverRecordedData
            self.initialized = true
            if let slot = self.slot, self.slotOwnershipGeneration != 0 {
                _ = slot.configureQuiescent(
                    ownerGeneration: self.slotOwnershipGeneration,
                    deliverBlock: delegate.deliverRecordedData,
                    gateWordPointer: self.atomicWordPointer,
                    gateAdmittedPointer: self.admittedDeliveriesPointer,
                    linkAuthWordPointer: self.linkAuthorization?.rawWordPointer,
                    linkAuthAdmittedPointer: self.linkAuthorization?.rawAdmittedDeliveriesPointer,
                    deliveredCallbacksPointer: self.deliveredCallbacksPointer,
                    deliveredFramesPointer: self.deliveredFramesPointer,
                    formatMismatchPointer: self.formatMismatchCallbacksPointer,
                    format: self.timing.format
                )
            }
            return true
        }
    }

    internal func initializeRecording() -> Bool {
        onControlQueue {
            guard self.initialized, !self.detached, !self.permanentlyClosed else { return false }
            self.recordingInitialized = true
            return true
        }
    }

    /// Phase 1 of `startRecording()` (serialized on `controlQueue`, returns delegate to notify OFF `controlQueue`).
    internal func beginStartRecording() -> (ok: Bool, delegate: (any LKRTCAudioDeviceDelegate)?, startGeneration: UInt64) {
        onControlQueue {
            guard self.initialized, !self.detached, !self.permanentlyClosed,
                  let delegate = self.delegate, let deliver = self.deliverBlock else {
                return (false, nil, 0)
            }
            self.recording = true
            let gen = self.currentGeneration
            if let slot = self.slot, self.slotOwnershipGeneration != 0 {
                _ = slot.configureQuiescent(
                    ownerGeneration: self.slotOwnershipGeneration,
                    deliverBlock: deliver,
                    gateWordPointer: self.atomicWordPointer,
                    gateAdmittedPointer: self.admittedDeliveriesPointer,
                    linkAuthWordPointer: self.linkAuthorization?.rawWordPointer,
                    linkAuthAdmittedPointer: self.linkAuthorization?.rawAdmittedDeliveriesPointer,
                    deliveredCallbacksPointer: self.deliveredCallbacksPointer,
                    deliveredFramesPointer: self.deliveredFramesPointer,
                    formatMismatchPointer: self.formatMismatchCallbacksPointer,
                    format: self.timing.format
                )
            }
            return (true, delegate, gen)
        }
    }

    /// Phase 2 of `startRecording()` after ADM notifications complete (serialized on `controlQueue`).
    internal func commitStartRecording(startGeneration: UInt64) {
        var reverifier: (@Sendable () -> Void)?
        onControlQueue {
            guard !self.detached, !self.permanentlyClosed, self.initialized, self.recording else {
                return
            }
            let curGen = self.currentGeneration
            if curGen != startGeneration {
                // Uncertainty happened while ADM notification ran: do NOT commit an older activation!
                if self.requiresBoundaryVerification {
                    reverifier = self.onReverificationNeeded
                }
                return
            }
            let opened = self.tryCommitOpenOnControlQueue(expectedGeneration: curGen)
            if !opened && self.requiresBoundaryVerification && !self.boundaryVerified {
                reverifier = self.onReverificationNeeded
            }
        }
        reverifier?()
    }

    /// Recording stop: synchronously closes gate and advances generation, then quiesces slot on `controlQueue`.
    internal func stopRecording() {
        _ = closeAndAdvanceGenerationSynchronously()
        onControlQueue {
            self.recording = false
            self.recordingInitialized = false
            self.boundaryVerified = false
            self.verifiedGeneration = 0
            self.verifiedGenerationAtomic.store(0)
            self.ensureClosedAndQuiescedOnControlQueue()
        }
    }

    /// Device termination: synchronously closes gate and advances generation, clears ADM references on `controlQueue`.
    internal func terminateDeviceState() {
        externalGateIntentLock.withLock { intent in
            intent.latestIssuedSeq &+= 1
            intent.appliedSeq = intent.latestIssuedSeq
            intent.enabled = false
            _ = closeAndAdvanceGenerationSynchronously()
        }
        onControlQueue {
            self.recording = false
            self.recordingInitialized = false
            self.initialized = false
            self.detached = true
            self.boundaryVerified = false
            self.verifiedGeneration = 0
            self.verifiedGenerationAtomic.store(0)
            self.delegate = nil
            self.deliverBlock = nil
            self.ensureClosedAndQuiescedOnControlQueue()
        }
    }

    /// Stream `.willStop`: synchronously closes gate and advances generation, then quiesces slot on `controlQueue`.
    internal func handleStreamWillStop(streamVersion: UInt64 = UInt64.max) {
        _ = closeAndAdvanceGenerationSynchronously()
        onControlQueue {
            guard streamVersion >= self.appliedStreamVersion else { return }
            if streamVersion != UInt64.max {
                self.appliedStreamVersion = streamVersion
            }
            self.streamActive = false
            if self.requiresBoundaryVerification {
                self.boundaryVerified = false
                self.verifiedGeneration = 0
                self.verifiedGenerationAtomic.store(0)
            }
            self.ensureClosedAndQuiescedOnControlQueue()
        }
    }

    /// Phase 1 of stream `.willStart(timing)`: synchronously closes gate and advances generation,
    /// updates format while quiescent on `controlQueue`, returns delegate to notify OFF `controlQueue`.
    internal func prepareForStreamWillStart(
        timing: StreamTiming,
        streamVersion: UInt64 = UInt64.max
    ) -> (delegate: (any LKRTCAudioDeviceDelegate)?, restartGeneration: UInt64) {
        _ = closeAndAdvanceGenerationSynchronously()
        return onControlQueue { () -> ((any LKRTCAudioDeviceDelegate)?, UInt64) in
            guard streamVersion >= self.appliedStreamVersion else {
                return (nil, self.currentGeneration)
            }
            if streamVersion != UInt64.max {
                self.appliedStreamVersion = streamVersion
            }
            self.streamActive = false
            self.timing = timing
            if self.requiresBoundaryVerification {
                self.boundaryVerified = false
                self.verifiedGeneration = 0
                self.verifiedGenerationAtomic.store(0)
            }
            let gen = self.closeAndAdvanceGenerationSynchronously()
            if let slot = self.slot, self.slotOwnershipGeneration != 0 {
                _ = slot.updateFormatQuiescent(ownerGeneration: self.slotOwnershipGeneration, format: timing.format)
            }
            guard !self.detached, !self.permanentlyClosed, self.initialized else { return (nil, gen) }
            return (self.delegate, gen)
        }
    }

    /// Phase 2 of stream `.willStart(timing)` after ADM notifications finish (serialized on `controlQueue`).
    internal func completeStreamDidStart(
        timing: StreamTiming,
        restartGeneration: UInt64,
        streamVersion: UInt64 = UInt64.max
    ) {
        var reverifier: (@Sendable () -> Void)?
        onControlQueue {
            guard streamVersion >= self.appliedStreamVersion else { return }
            if streamVersion != UInt64.max {
                self.appliedStreamVersion = streamVersion
            }
            self.timing = timing
            self.streamActive = true
            guard !self.detached, !self.permanentlyClosed else { return }
            let curGen = self.currentGeneration
            guard curGen == restartGeneration else {
                // Another uncertainty happened after `.willStart` began: do not commit!
                if self.requiresBoundaryVerification {
                    reverifier = self.onReverificationNeeded
                }
                return
            }
            if self.requiresBoundaryVerification {
                // Generation advanced on stream restart; require fresh verification evidence before opening.
                reverifier = self.onReverificationNeeded
            } else {
                _ = self.tryCommitOpenOnControlQueue(expectedGeneration: curGen)
            }
        }
        reverifier?()
    }

    // MARK: - Atomic open commit (MUST be called strictly on `controlQueue`)

    @discardableResult
    private func tryCommitOpenOnControlQueue(expectedGeneration: UInt64) -> Bool {
        guard !permanentlyClosed,
              !detached,
              initialized,
              recording,
              streamActive,
              externalGateIntentLock.withLock({ $0.enabled }),
              let slot,
              slotOwnershipGeneration != 0 else {
            return false
        }

        if requiresBoundaryVerification {
            guard boundaryVerified, verifiedGeneration == expectedGeneration else {
                return false
            }
        }

        // Confirm generation has not moved before touching the slot lease.
        guard currentGeneration == expectedGeneration else {
            return false
        }

        // Activate slot lease first (audio callback STILL cannot deliver because word bit 0 == 0!).
        guard slot.activateLease(ownerGeneration: slotOwnershipGeneration) else {
            return false
        }

        // Optional hook for deterministic concurrency tests (injects an invalidation right before open CAS).
        testingHookBeforeOpenCommit?(expectedGeneration)

        // Commit openBit = 1 atomically only if intent is still enabled AND generation is still `expectedGeneration`!
        let committed: Bool = externalGateIntentLock.withLock { intent in
            guard intent.enabled else { return false }
            let closedExpected = Int64(bitPattern: expectedGeneration << 1)
            let openDesired = Int64(bitPattern: (expectedGeneration << 1) | 1)
            let currentWord = word.load()
            if currentWord == openDesired {
                return true
            }
            return word.compareExchange(expected: closedExpected, desired: openDesired)
        }
        if committed {
            return true
        }

        // A concurrent uncertainty or gate close arrived before our CAS!
        // Roll back the slot lease immediately; audio never saw openBit == 1.
        slot.deactivateAndQuiesceLease(ownerGeneration: slotOwnershipGeneration)
        return false
    }
}
