// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import LiveKitWebRTC
import MicLinkCore
import os

internal enum StreamPrepareStatus {
    case prepared
    case staleOrRetired
    case stalled
}

/// Unified audio-delivery gate shared by `RTCLink` and `CaptureDeviceAdapter` (R1–R3).
///
/// - **One packed 64-bit atomic word** `(generation << 1) | openBit`: read lock-free on the RT thread.
/// - **One atomic lifecycle state** (`.installed` -> `.retired` -> `.reclaimed`, R1): retiring is
///   one lock-free/queue-free step; once retired, nothing can ever reopen it.
/// - **One short leaf lock** (`stateLock`): replaces the old separate `controlQueue` + intent lock;
///   NEVER waits for audio callbacks and NEVER calls into `CaptureFanOut` or ADM `dispatchSync`.
/// - **One permitted bounded wait (R2)**: standalone `setExternalGate(false)` waits at most
///   `quiesceTimeoutNs` (100 ms) via `waitForAdmittedDeliveriesToEnd()` OUTSIDE `stateLock`, and
///   on timeout routes retirement through the owning `CaptureFanOut`.
public final class CaptureAudioGate: @unchecked Sendable {
    private static let logger = Logger(subsystem: "do.claude.skymic.rtc", category: "CaptureAudioGate")

    private let word = RTAtomicInt64(1 << 1)
    private let admittedDeliveriesCounter = RTAtomicInt32(0)
    private let quiesceTimeoutCounter = RTAtomicInt64(0)
    private let verifiedGenerationAtomic = RTAtomicInt64(0)
    private let deliveredCallbacksCounter = RTAtomicInt64(0)
    private let deliveredFramesCounter = RTAtomicInt64(0)
    private let formatMismatchCallbacksCounter = RTAtomicInt64(0)
    private let lifecycleState = RTAtomicInt32(AdapterLifecycleState.installed.rawValue)
    public let quiesceTimeoutNs: UInt64

    private struct State: @unchecked Sendable {
        var latestIssuedSeq: UInt64 = 0
        var appliedSeq: UInt64 = 0
        var externalGateEnabled: Bool
        var onQuiesceTimeout: (@Sendable (RevocationQuiesceResult) -> Void)?
        var onStandaloneRevocationTimeout: (@Sendable () -> Void)?

        var initialized: Bool = false
        var recordingInitialized: Bool = false
        var recording: Bool = false
        var streamActive: Bool = false
        var requiresBoundaryVerification: Bool
        var boundaryVerified: Bool = false
        var verifiedGeneration: UInt64 = 0

        var timing: StreamTiming
        var appliedStreamVersion: UInt64 = 0
        var delegate: (any LKRTCAudioDeviceDelegate)?
        var deliverBlock: LKRTCAudioDeviceDeliverRecordedDataBlock?
        var slot: CaptureFanOutSlot?
        var slotIndex: Int?
        var slotOwnershipGeneration: UInt64 = 0
        var linkAuthorization: LinkAudioAuthorization?
        var onLinkedExternalGate: (@Sendable (Bool) -> Void)?
        var interruptionNotificationCount: Int = 0
        var parameterNotificationCount: Int = 0
    }

    /// Short leaf lock protecting control-side state only. NEVER acquired on audio threads,
    /// NEVER held across any wait, ADM `dispatchSync`, or `CaptureFanOut` call.
    private let stateLock: OSAllocatedUnfairLock<State>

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
        _ = label
        self.quiesceTimeoutNs = quiesceTimeoutNs
        self.stateLock = OSAllocatedUnfairLock(initialState: State(
            externalGateEnabled: externalGateEnabled,
            onQuiesceTimeout: onQuiesceTimeout,
            requiresBoundaryVerification: requiresBoundaryVerification,
            timing: initialTiming
        ))
    }

    // MARK: - Lock-free atomic accessors (RT-safe)

    internal var atomicWordPointer: UnsafeMutablePointer<Int64> { word.rawStoragePointer }
    internal var admittedDeliveriesPointer: UnsafeMutablePointer<Int32> { admittedDeliveriesCounter.rawStoragePointer }
    internal var deliveredCallbacksPointer: UnsafeMutablePointer<Int64> { deliveredCallbacksCounter.rawStoragePointer }
    internal var deliveredFramesPointer: UnsafeMutablePointer<Int64> { deliveredFramesCounter.rawStoragePointer }
    internal var formatMismatchCallbacksPointer: UnsafeMutablePointer<Int64> { formatMismatchCallbacksCounter.rawStoragePointer }

    internal var retainedAtomicBoxes: [AnyObject] {
        [word, admittedDeliveriesCounter, deliveredCallbacksCounter, deliveredFramesCounter, formatMismatchCallbacksCounter]
    }

    internal var lifecycle: AdapterLifecycleState {
        AdapterLifecycleState(rawValue: lifecycleState.load()) ?? .retired
    }

    internal var isRetired: Bool {
        lifecycleState.load() != AdapterLifecycleState.installed.rawValue
    }

    internal var isDetachedForTesting: Bool { isRetired }

    internal var hasInFlightCallbacks: Bool {
        if admittedDeliveriesCounter.load() > 0 { return true }
        return stateLock.withLock { $0.slot?.hasInFlightCallbacks ?? false }
    }

    public var admittedDeliveriesCount: Int32 { admittedDeliveriesCounter.load() }
    public var quiesceTimeoutCount: Int64 { quiesceTimeoutCounter.load() }
    public var deliveredCallbacks: Int64 { deliveredCallbacksCounter.load() }
    public var deliveredFrames: Int64 { deliveredFramesCounter.load() }
    public var formatMismatchCallbacks: Int64 { formatMismatchCallbacksCounter.load() }

    @inline(__always)
    public var isOpenForAudioThread: Bool { (word.load() & 1) != 0 }

    internal var isEffectivelyOpenForAudio: Bool {
        guard (word.load() & 1) != 0 else { return false }
        if let auth = stateLock.withLock({ $0.linkAuthorization }) {
            return auth.isOpen
        }
        return true
    }

    public var currentGeneration: UInt64 { UInt64(bitPattern: word.load()) >> 1 }

    public var isBoundaryVerified: Bool {
        let curGen = currentGeneration
        let verGen = UInt64(bitPattern: verifiedGenerationAtomic.load())
        return verGen != 0 && verGen == curGen
    }

    public var isGateOpen: Bool { isOpenForAudioThread }

    @discardableResult
    public func closeAndAdvanceGenerationSynchronously() -> UInt64 {
        while true {
            let cur = word.load()
            let curGen = UInt64(bitPattern: cur) >> 1
            let nextGen = curGen &+ 1
            let desired = Int64(bitPattern: nextGen << 1)
            if word.compareExchange(expected: cur, desired: desired) {
                verifiedGenerationAtomic.store(0)
                return nextGen
            }
        }
    }

    /// R2 sole bounded capture revocation wait (max `quiesceTimeoutNs` = 100 ms; NEVER holds `stateLock`).
    @discardableResult
    public func waitForAdmittedDeliveriesToEnd(timeoutNs: UInt64? = nil) -> RevocationQuiesceResult {
        let boundNs = timeoutNs ?? quiesceTimeoutNs
        let outcome = rtWaitUntilZero(
            readCount: { self.admittedDeliveriesCounter.load() },
            timeoutNs: boundNs,
            isInterrupted: { self.isRetired }
        )
        switch outcome {
        case .drained(let waitedNs):
            return RevocationQuiesceResult(completed: true, exceededTimeout: false, waitedNs: waitedNs, remainingAdmitted: 0)
        case .interrupted(let waitedNs, let remaining):
            return RevocationQuiesceResult(completed: false, exceededTimeout: false, waitedNs: waitedNs, remainingAdmitted: remaining)
        case .timedOut(let elapsed, let remaining):
            quiesceTimeoutCounter.addAndFetch(1)
            let result = RevocationQuiesceResult(completed: false, exceededTimeout: true, waitedNs: elapsed, remainingAdmitted: remaining)
            Self.logger.error(
                "CaptureAudioGate quiesce bound exceeded: waitedMs=\(Double(elapsed) / 1_000_000.0, privacy: .public) remaining=\(remaining, privacy: .public)"
            )
            let reporter = stateLock.withLock { $0.onQuiesceTimeout }
            reporter?(result)
            return result
        }
    }

    // MARK: - R1/R2 Retirement & Reclamation

    /// R1: One atomic retirement step (no queue, no wait). Permanently forbids reopening.
    @discardableResult
    internal func retireSynchronously() -> Bool {
        let first = lifecycleState.compareExchange(
            expected: AdapterLifecycleState.installed.rawValue,
            desired: AdapterLifecycleState.retired.rawValue
        )
        _ = closeAndAdvanceGenerationSynchronously()
        let bound: (slot: CaptureFanOutSlot, gen: UInt64)? = stateLock.withLock { state in
            state.latestIssuedSeq &+= 1
            state.appliedSeq = state.latestIssuedSeq
            state.externalGateEnabled = false
            state.recording = false
            state.recordingInitialized = false
            state.initialized = false
            state.boundaryVerified = false
            state.verifiedGeneration = 0
            _ = closeAndAdvanceGenerationSynchronously()
            if let slot = state.slot, state.slotOwnershipGeneration != 0 {
                return (slot, state.slotOwnershipGeneration)
            }
            return nil
        }
        bound?.slot.retireAtomically(ownerGeneration: bound!.gen)
        return first
    }

    /// R2: Called ONLY by `CaptureFanOut.reclaimQueue` strictly AFTER `slot.lease.inFlightCount == 0`.
    internal func finishReclamationAfterDrain() {
        let released: [AnyObject] = stateLock.withLockUnchecked { state in
            var objs: [AnyObject] = []
            if let d = state.delegate { objs.append(d) }
            if let b = state.deliverBlock { objs.append(b as AnyObject) }
            if let a = state.linkAuthorization { objs.append(a) }
            state.delegate = nil
            state.deliverBlock = nil
            state.slot = nil
            state.slotIndex = nil
            state.slotOwnershipGeneration = 0
            state.linkAuthorization = nil
            state.onLinkedExternalGate = nil
            state.onStandaloneRevocationTimeout = nil
            return objs
        }
        lifecycleState.store(AdapterLifecycleState.reclaimed.rawValue)
        withExtendedLifetime(released) {}
    }

    internal func setOnStandaloneRevocationTimeout(_ handler: (@Sendable () -> Void)?) {
        stateLock.withLock { $0.onStandaloneRevocationTimeout = handler }
    }

    // MARK: - Link Authorization & External Gate

    internal func bindLinkAuthorization(
        _ authorization: LinkAudioAuthorization,
        onExternalGate: @escaping @Sendable (Bool) -> Void
    ) {
        let shouldOpen: (Bool, UInt64) = stateLock.withLock { state in
            guard !isRetired else { return (false, 0) }
            state.linkAuthorization = authorization
            state.onLinkedExternalGate = onExternalGate
            state.requiresBoundaryVerification = false
            state.latestIssuedSeq &+= 1
            state.appliedSeq = state.latestIssuedSeq
            state.externalGateEnabled = true
            state.boundaryVerified = false
            state.verifiedGeneration = 0
            verifiedGenerationAtomic.store(0)
            if let slot = state.slot, state.slotOwnershipGeneration != 0 {
                _ = slot.setLinkAuthPointersIfQuiescent(
                    ownerGeneration: state.slotOwnershipGeneration,
                    linkAuthWordPointer: authorization.rawWordPointer,
                    linkAuthAdmittedPointer: authorization.rawAdmittedDeliveriesPointer,
                    retainedLinkAuthAtomics: authorization.retainedAtomicBoxes
                )
            }
            return (state.initialized && state.recording && state.streamActive, currentGeneration)
        }
        if shouldOpen.0 {
            _ = tryCommitOpen(expectedGeneration: shouldOpen.1)
        }
    }

    internal func setTestingHookBeforeDeliveryRecheck(_ hook: (@Sendable () -> Void)?) {
        let target = stateLock.withLock { ($0.slot, $0.slotOwnershipGeneration) }
        if let slot = target.0, target.1 != 0 {
            _ = slot.setTestingHookIfQuiescent(ownerGeneration: target.1, beforeRecheck: true, hook: hook)
        }
    }

    internal func setTestingHookAfterFinalAuthReadBeforeDeliver(_ hook: (@Sendable () -> Void)?) {
        let target = stateLock.withLock { ($0.slot, $0.slotOwnershipGeneration) }
        if let slot = target.0, target.1 != 0 {
            _ = slot.setTestingHookIfQuiescent(ownerGeneration: target.1, beforeRecheck: false, hook: hook)
        }
    }

    internal func configureForLink(requireExplicitGate: Bool) {
        _ = closeAndAdvanceGenerationSynchronously()
        let target = stateLock.withLock { state -> (CaptureFanOutSlot?, UInt64) in
            state.requiresBoundaryVerification = true
            state.latestIssuedSeq &+= 1
            state.appliedSeq = state.latestIssuedSeq
            state.externalGateEnabled = !requireExplicitGate
            state.boundaryVerified = false
            state.verifiedGeneration = 0
            _ = closeAndAdvanceGenerationSynchronously()
            return (state.slot, state.slotOwnershipGeneration)
        }
        if let slot = target.0, target.1 != 0 {
            slot.deactivateLease(ownerGeneration: target.1)
        }
    }

    @discardableResult
    internal func commitBoundaryVerified(evidenceGeneration: UInt64) -> (committed: Bool, newlyVerified: Bool) {
        let prep: (ok: Bool, newlyVerified: Bool) = stateLock.withLock { state in
            guard !isRetired, currentGeneration == evidenceGeneration else { return (false, false) }
            let wasVerified = state.boundaryVerified && state.verifiedGeneration == evidenceGeneration
            state.boundaryVerified = true
            state.verifiedGeneration = evidenceGeneration
            verifiedGenerationAtomic.store(Int64(bitPattern: evidenceGeneration))
            guard currentGeneration == evidenceGeneration else {
                state.boundaryVerified = false
                state.verifiedGeneration = 0
                verifiedGenerationAtomic.store(0)
                return (false, false)
            }
            return (true, !wasVerified)
        }
        guard prep.ok else { return (false, false) }
        if !tryCommitOpen(expectedGeneration: evidenceGeneration) && currentGeneration != evidenceGeneration {
            stateLock.withLock { state in
                state.boundaryVerified = false
                state.verifiedGeneration = 0
                verifiedGenerationAtomic.store(0)
            }
            return (false, false)
        }
        return (true, prep.newlyVerified)
    }

    public func setExternalGate(_ open: Bool) {
        if let linkedHandler = stateLock.withLock({ $0.onLinkedExternalGate }) {
            linkedHandler(open)
            return
        }

        let seq: UInt64 = stateLock.withLock { state in
            state.latestIssuedSeq &+= 1
            let assigned = state.latestIssuedSeq
            if !open {
                state.externalGateEnabled = false
                state.appliedSeq = assigned
                _ = closeAndAdvanceGenerationSynchronously()
                if let slot = state.slot, state.slotOwnershipGeneration != 0 {
                    slot.deactivateLease(ownerGeneration: state.slotOwnershipGeneration)
                }
            }
            return assigned
        }

        testingHookBeforeApplyingExternalGate?(seq, open)

        if !open {
            // R2 exception: revoking capture waits boundedly (<= 100 ms) OUTSIDE any lock.
            let qRes = waitForAdmittedDeliveriesToEnd()
            if qRes.exceededTimeout {
                let onTimeout = stateLock.withLock { $0.onStandaloneRevocationTimeout }
                if let onTimeout {
                    // route through owning CaptureFanOut's single retire operation so slot returns to `.free`.
                    onTimeout()
                } else {
                    retireSynchronously()
                }
            }
            return
        }

        let openGen: UInt64? = stateLock.withLock { state in
            guard !isRetired, seq == state.latestIssuedSeq else { return nil }
            state.appliedSeq = seq
            state.externalGateEnabled = true
            return currentGeneration
        }
        if let openGen {
            _ = tryCommitOpen(expectedGeneration: openGen)
        }
    }

    internal var isExternalGateEnabledForTesting: Bool {
        stateLock.withLock { $0.externalGateEnabled }
    }

    // MARK: - Slot Binding & CaptureDeviceAdapter Lifecycle

    internal func bindSlot(
        index: Int,
        slot: CaptureFanOutSlot,
        ownershipGeneration: UInt64,
        timing: StreamTiming,
        streamActive: Bool,
        streamVersion: UInt64 = 1
    ) {
        stateLock.withLock { state in
            state.slotIndex = index
            state.slot = slot
            state.slotOwnershipGeneration = ownershipGeneration
            if streamVersion >= state.appliedStreamVersion {
                state.appliedStreamVersion = streamVersion
                state.timing = timing
                state.streamActive = streamActive
            }
        }
    }

    internal func reconcileStreamSnapshotPhase1(
        timing: StreamTiming,
        streamActive: Bool,
        streamVersion: UInt64
    ) -> (status: StreamPrepareStatus, delegate: (any LKRTCAudioDeviceDelegate)?, restartGeneration: UInt64) {
        stateLock.withLockUnchecked { state in
            guard !isRetired, streamVersion >= state.appliedStreamVersion else {
                return (.staleOrRetired, nil, currentGeneration)
            }
            state.appliedStreamVersion = streamVersion
            state.timing = timing
            if !streamActive {
                state.streamActive = false
                _ = closeAndAdvanceGenerationSynchronously()
                if let slot = state.slot, state.slotOwnershipGeneration != 0 {
                    slot.deactivateLease(ownerGeneration: state.slotOwnershipGeneration)
                }
                return (.prepared, nil, currentGeneration)
            }
            let gen = closeAndAdvanceGenerationSynchronously()
            if let slot = state.slot, state.slotOwnershipGeneration != 0 {
                guard slot.updateFormatIfQuiescent(ownerGeneration: state.slotOwnershipGeneration, format: timing.format) else {
                    return (.stalled, nil, gen)
                }
            }
            if state.initialized, let delegate = state.delegate {
                state.streamActive = false
                return (.prepared, delegate, gen)
            }
            state.streamActive = true
            return (.prepared, nil, gen)
        }
    }

    internal func reconcileStreamSnapshotPhase2(
        timing: StreamTiming,
        restartGeneration: UInt64,
        streamVersion: UInt64
    ) {
        let shouldOpen: Bool = stateLock.withLock { state in
            guard !isRetired, streamVersion >= state.appliedStreamVersion else { return false }
            state.appliedStreamVersion = streamVersion
            state.timing = timing
            state.streamActive = true
            return currentGeneration == restartGeneration
        }
        if shouldOpen {
            _ = tryCommitOpen(expectedGeneration: restartGeneration)
        }
    }

    internal var isStreamActiveForTesting: Bool { stateLock.withLock { $0.streamActive } }
    internal var currentSlot: CaptureFanOutSlot? { stateLock.withLock { $0.slot } }
    internal var currentTiming: StreamTiming { stateLock.withLock { $0.timing } }
    internal var isInitialized: Bool { stateLock.withLock { $0.initialized } }
    internal var isRecordingInitialized: Bool { stateLock.withLock { $0.recordingInitialized } }
    internal var isRecording: Bool { stateLock.withLock { $0.recording } }
    internal var wantsCaptureSink: Bool {
        stateLock.withLock { $0.initialized && $0.recording && !isRetired }
    }
    internal var notificationCounts: (interrupted: Int, parametersChanged: Int) {
        stateLock.withLock { ($0.interruptionNotificationCount, $0.parameterNotificationCount) }
    }
    internal func recordADMNotifications() {
        stateLock.withLock { state in
            state.interruptionNotificationCount += 1
            state.parameterNotificationCount += 1
        }
    }
    internal var isActiveForADMNotification: Bool {
        stateLock.withLock { $0.initialized && !isRetired }
    }

    internal func initializeDevice(with delegate: any LKRTCAudioDeviceDelegate) -> Bool {
        stateLock.withLockUnchecked { state in
            guard !isRetired else { return false }
            state.delegate = delegate
            state.deliverBlock = delegate.deliverRecordedData
            state.initialized = true
            if let slot = state.slot, state.slotOwnershipGeneration != 0 {
                _ = slot.configureIfQuiescent(
                    ownerGeneration: state.slotOwnershipGeneration,
                    deliverBlock: delegate.deliverRecordedData,
                    gateWordPointer: atomicWordPointer,
                    gateAdmittedPointer: admittedDeliveriesPointer,
                    linkAuthWordPointer: state.linkAuthorization?.rawWordPointer,
                    linkAuthAdmittedPointer: state.linkAuthorization?.rawAdmittedDeliveriesPointer,
                    deliveredCallbacksPointer: deliveredCallbacksPointer,
                    deliveredFramesPointer: deliveredFramesPointer,
                    formatMismatchPointer: formatMismatchCallbacksPointer,
                    retainedGateAtomics: retainedAtomicBoxes,
                    retainedLinkAuthAtomics: state.linkAuthorization?.retainedAtomicBoxes ?? [],
                    format: state.timing.format
                )
            }
            return true
        }
    }

    internal func initializeRecording() -> Bool {
        stateLock.withLock { state in
            guard state.initialized, !isRetired else { return false }
            state.recordingInitialized = true
            return true
        }
    }

    internal func beginStartRecording() -> (ok: Bool, delegate: (any LKRTCAudioDeviceDelegate)?, startGeneration: UInt64) {
        stateLock.withLockUnchecked { state in
            guard state.initialized, !isRetired,
                  let delegate = state.delegate, let deliver = state.deliverBlock else {
                return (false, nil, 0)
            }
            state.recording = true
            let gen = currentGeneration
            if let slot = state.slot, state.slotOwnershipGeneration != 0 {
                let ok = slot.configureIfQuiescent(
                    ownerGeneration: state.slotOwnershipGeneration,
                    deliverBlock: deliver,
                    gateWordPointer: atomicWordPointer,
                    gateAdmittedPointer: admittedDeliveriesPointer,
                    linkAuthWordPointer: state.linkAuthorization?.rawWordPointer,
                    linkAuthAdmittedPointer: state.linkAuthorization?.rawAdmittedDeliveriesPointer,
                    deliveredCallbacksPointer: deliveredCallbacksPointer,
                    deliveredFramesPointer: deliveredFramesPointer,
                    formatMismatchPointer: formatMismatchCallbacksPointer,
                    retainedGateAtomics: retainedAtomicBoxes,
                    retainedLinkAuthAtomics: state.linkAuthorization?.retainedAtomicBoxes ?? [],
                    format: state.timing.format
                )
                guard ok else {
                    state.recording = false
                    return (false, nil, 0)
                }
            }
            return (true, delegate, gen)
        }
    }

    internal func commitStartRecording(startGeneration: UInt64) {
        let ok: Bool = stateLock.withLock { state in
            !isRetired && state.initialized && state.recording && currentGeneration == startGeneration
        }
        if ok {
            _ = tryCommitOpen(expectedGeneration: startGeneration)
        }
    }

    internal func stopRecording() {
        _ = closeAndAdvanceGenerationSynchronously()
        let target = stateLock.withLock { state -> (CaptureFanOutSlot?, UInt64) in
            state.recording = false
            state.recordingInitialized = false
            state.boundaryVerified = false
            state.verifiedGeneration = 0
            _ = closeAndAdvanceGenerationSynchronously()
            return (state.slot, state.slotOwnershipGeneration)
        }
        if let slot = target.0, target.1 != 0 {
            slot.deactivateLease(ownerGeneration: target.1)
        }
    }

    /// Stream `.willStop`: closes gate and deactivates slot lease immediately (NEVER waits — R2).
    internal func handleStreamWillStop(streamVersion: UInt64 = UInt64.max) {
        _ = closeAndAdvanceGenerationSynchronously()
        let target = stateLock.withLock { state -> (CaptureFanOutSlot?, UInt64) in
            guard streamVersion >= state.appliedStreamVersion else { return (nil, 0) }
            if streamVersion != UInt64.max {
                state.appliedStreamVersion = streamVersion
            }
            state.streamActive = false
            if state.requiresBoundaryVerification {
                state.boundaryVerified = false
                state.verifiedGeneration = 0
            }
            _ = closeAndAdvanceGenerationSynchronously()
            return (state.slot, state.slotOwnershipGeneration)
        }
        if let slot = target.0, target.1 != 0 {
            slot.deactivateLease(ownerGeneration: target.1)
        }
    }

    /// Phase 1 of `.willStart(timing)`: returns explicit `StreamPrepareStatus`.
    /// NEVER waits for callbacks; reports `.stalled` if the slot still has a stalled callback.
    internal func prepareForStreamWillStart(
        timing: StreamTiming,
        streamVersion: UInt64 = UInt64.max
    ) -> (status: StreamPrepareStatus, delegate: (any LKRTCAudioDeviceDelegate)?, restartGeneration: UInt64) {
        _ = closeAndAdvanceGenerationSynchronously()
        return stateLock.withLockUnchecked { state in
            guard !isRetired else { return (.staleOrRetired, nil, 0) }
            guard streamVersion >= state.appliedStreamVersion else {
                return (.staleOrRetired, nil, currentGeneration)
            }
            if streamVersion != UInt64.max {
                state.appliedStreamVersion = streamVersion
            }
            state.streamActive = false
            state.timing = timing
            if state.requiresBoundaryVerification {
                state.boundaryVerified = false
                state.verifiedGeneration = 0
                verifiedGenerationAtomic.store(0)
            }
            let gen = closeAndAdvanceGenerationSynchronously()
            if let slot = state.slot, state.slotOwnershipGeneration != 0 {
                guard slot.updateFormatIfQuiescent(ownerGeneration: state.slotOwnershipGeneration, format: timing.format) else {
                    return (.stalled, nil, gen)
                }
            }
            guard state.initialized else { return (.prepared, nil, gen) }
            return (.prepared, state.delegate, gen)
        }
    }

    internal func completeStreamDidStart(
        timing: StreamTiming,
        restartGeneration: UInt64,
        streamVersion: UInt64 = UInt64.max
    ) {
        let shouldOpen: Bool = stateLock.withLock { state in
            guard !isRetired, streamVersion >= state.appliedStreamVersion else { return false }
            if streamVersion != UInt64.max {
                state.appliedStreamVersion = streamVersion
            }
            state.timing = timing
            state.streamActive = true
            return !state.requiresBoundaryVerification && currentGeneration == restartGeneration
        }
        if shouldOpen {
            _ = tryCommitOpen(expectedGeneration: restartGeneration)
        }
    }

    // MARK: - Atomic open commit

    @discardableResult
    private func tryCommitOpen(expectedGeneration: UInt64) -> Bool {
        let prep: (slot: CaptureFanOutSlot, gen: UInt64)? = stateLock.withLock { state in
            guard !isRetired,
                  state.initialized,
                  state.recording,
                  state.streamActive,
                  state.externalGateEnabled,
                  let slot = state.slot,
                  state.slotOwnershipGeneration != 0 else {
                return nil
            }
            if state.requiresBoundaryVerification {
                guard state.boundaryVerified, state.verifiedGeneration == expectedGeneration else {
                    return nil
                }
            }
            guard currentGeneration == expectedGeneration else { return nil }
            guard slot.activateLease(ownerGeneration: state.slotOwnershipGeneration) else { return nil }
            return (slot, state.slotOwnershipGeneration)
        }
        guard let prep else { return false }

        // Optional deterministic hook (outside lock so tests may call `closeAndAdvanceGenerationSynchronously`).
        testingHookBeforeOpenCommit?(expectedGeneration)

        let committed: Bool = stateLock.withLock { state in
            guard !isRetired,
                  state.initialized,
                  state.recording,
                  state.streamActive,
                  state.externalGateEnabled else { return false }
            if state.requiresBoundaryVerification {
                guard state.boundaryVerified, state.verifiedGeneration == expectedGeneration else {
                    return false
                }
            }
            let closedExpected = Int64(bitPattern: expectedGeneration << 1)
            let openDesired = Int64(bitPattern: (expectedGeneration << 1) | 1)
            if word.load() == openDesired { return true }
            return word.compareExchange(expected: closedExpected, desired: openDesired)
        }
        if committed {
            return true
        }

        // Concurrent invalidation won before CAS: deactivate lease immediately without waiting.
        prep.slot.deactivateLease(ownerGeneration: prep.gen)
        return false
    }
}
