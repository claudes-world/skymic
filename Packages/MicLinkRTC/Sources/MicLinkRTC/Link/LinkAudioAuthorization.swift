// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import os

/// Monotonic collection token minted when a statistics query is issued.
/// Carries the authorization epoch and monotonic request timestamp so any outstanding
/// collection started before a revocation is discarded, and any collection requested before
/// WebRTC's statistics cache lifetime has elapsed is rejected — completely independent of
/// wall-clock time (`gettimeofday` / NTP / system clock jumps in either direction).
public struct StatisticsCollectionToken: Equatable, Sendable {
    public let epoch: UInt64
    public let requestedAtMonotonicNs: UInt64
    public let freshnessDeadlineNs: UInt64

    public init(
        epoch: UInt64,
        requestedAtMonotonicNs: UInt64,
        freshnessDeadlineNs: UInt64
    ) {
        self.epoch = epoch
        self.requestedAtMonotonicNs = requestedAtMonotonicNs
        self.freshnessDeadlineNs = freshnessDeadlineNs
    }

    /// True iff this collection was requested strictly after the monotonic statistics cache
    /// lifetime following the last revocation.
    public var isEligibleForFreshness: Bool {
        requestedAtMonotonicNs > freshnessDeadlineNs
    }

    /// Remaining monotonic nanoseconds until a newly requested collection can count.
    public var remainingCacheWaitNs: UInt64 {
        if requestedAtMonotonicNs > freshnessDeadlineNs { return 0 }
        let diff = freshnessDeadlineNs - requestedAtMonotonicNs
        return diff == UInt64.max ? UInt64.max : (diff + 1)
    }
}

/// Outcome of control-side bounded quiescence for already-admitted sender audio deliveries
/// during revocation.
public struct RevocationQuiesceResult: Equatable, Sendable {
    public let completed: Bool
    public let exceededTimeout: Bool
    public let waitedNs: UInt64
    public let remainingAdmitted: Int32

    public init(
        completed: Bool,
        exceededTimeout: Bool,
        waitedNs: UInt64,
        remainingAdmitted: Int32
    ) {
        self.completed = completed
        self.exceededTimeout = exceededTimeout
        self.waitedNs = waitedNs
        self.remainingAdmitted = remainingAdmitted
    }
}

/// Single authorization object owned by one `RTCLink` holding the verdict:
/// "this link may carry audio".
///
/// Shape & concurrency guarantees:
/// - **One 64-bit atomic word** `(epoch << 1) | openBit`:
///   - Real-time audio threads (both sender capture and receiver device playout) ONLY read
///     this atomic word — zero locks, zero heap allocations.
///   - Bit 0 is the open bit (`1` = audio authorized, `0` = audio forbidden/zeroed).
///   - Bits 63..1 hold the monotonically increasing epoch (starts at 1, increments on every revocation).
/// - **Immediate revocation from any thread (purely monotonic freshness, no wall-clock time)**:
///   - `revoke(permanent:)` atomically starts a new monotonic epoch (`openBit = 0`, `epoch += 1`),
///     invalidating all outstanding statistics collections, and sets the monotonic
///     `freshnessDeadlineNs` to at least `monotonicClockNs() + statsCacheLifetimeNs`.
/// - **Serialized opening only with post-cache-expiry evidence from the current epoch**:
///   - Only a serialized step on `RTCLink.workQueue` may call `tryAuthorizeOnWorkQueue`, and it
///     opens bit 0 ONLY when `collection.epoch == currentEpoch`,
///     `collection.requestedAtMonotonicNs > freshnessDeadlineNs` (strictly requested after the
///     statistics cache lifetime has passed on the monotonic clock), external gate intent is
///     enabled, and the authorization is not permanently revoked.
public final class LinkAudioAuthorization: @unchecked Sendable {
    /// Internal revocation lifecycle state:
    /// - `.open`: audio authorized (`openBit == 1`).
    /// - `.closedDraining`: revoked while admitted capture callbacks have not yet ended;
    ///   authorization cannot reopen and the revocation transition is not complete.
    /// - `.closed`: revoked and all admitted callbacks have ended; eligible for fresh verification.
    /// - `.failedClosed`: permanently closed (normal teardown or 100 ms quiesce bound exceeded).
    internal enum RevocationState: Int32, Equatable, Sendable {
        case open = 0
        case closedDraining = 1
        case closed = 2
        case failedClosed = 3
    }

    public enum CommitResult: Equatable, Sendable {
        case authorized(newlyVerified: Bool, opened: Bool)
        case staleEpoch
        case staleCache(remainingWaitNs: UInt64)
        case permanentlyClosed
    }

    private static let logger = Logger(subsystem: "do.claude.skymic.rtc", category: "LinkAudioAuthorization")

    /// WebRTC M150 `RTCStatsCollector` caches reports for 50 ms on the monotonic clock
    /// (`50 * kNumMicrosecsPerMillisec`). Using 60 ms provides a 10 ms safety margin so any
    /// collection requested strictly after `freshnessDeadlineNs` cannot receive a pre-revocation cache hit.
    public static let defaultStatsCacheLifetimeNs: UInt64 = 60_000_000

    /// Default upper bound (100 ms) for control-side quiescence of already-admitted capture deliveries
    /// during revocation. A normal RT delivery completes in < 1 ms; exceeding this bound is reported
    /// rather than deadlocking the control side.
    public static let defaultRevocationQuiesceTimeoutNs: UInt64 = 100_000_000

    /// Strictly monotonic nanoseconds (`mach_absolute_time` via `DispatchTime`), completely
    /// unaffected by forward or backward system wall-clock adjustments.
    public static func defaultMonotonicClockNs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    /// Packed 64-bit atomic word: bits 63..1 = epoch (>= 1), bit 0 = open bit (0 = closed).
    private let word = RTAtomicInt64(1 << 1)
    /// Lock-free count of capture audio deliveries currently in their pre-check/admitted section.
    /// Incremented with full barrier on the audio thread BEFORE the second full-word read.
    private let admittedDeliveriesCounter = RTAtomicInt32(0)
    /// Cumulative number of revocations whose bounded control-side quiesce wait exceeded `quiesceTimeoutNs`.
    private let quiesceTimeoutCounter = RTAtomicInt64(0)
    private let monotonicClockNs: @Sendable () -> UInt64
    public let statsCacheLifetimeNs: UInt64
    public let quiesceTimeoutNs: UInt64

    private struct ControlState {
        var permanentlyRevoked: Bool = false
        var revocationState: RevocationState = .closed
        var drainingEpoch: UInt64 = 0
        var pendingWorkQueueRevocationEpoch: UInt64 = 0
        var lastRevocationMonotonicNs: UInt64 = 0
        var freshnessDeadlineNs: UInt64 = 0
        var externalGateEnabled: Bool
        var latestExternalGateSeq: UInt64 = 0
        var appliedExternalGateSeq: UInt64 = 0
        var verifiedEpoch: UInt64 = 0
        var verifiedCollectionRequestNs: UInt64 = 0
        var onQuiesceTimeout: (@Sendable (RevocationQuiesceResult) -> Void)?
    }

    /// Short non-RT lock synchronizing control-side revocation epoch/deadline + open commit.
    /// NEVER acquired on real-time audio threads.
    private let lock: OSAllocatedUnfairLock<ControlState>

    /// Optional testing hook executed between external-gate sequence allocation and serialized application.
    internal var testingHookBeforeApplyExternalGate: (@Sendable (UInt64, Bool) -> Void)?
    /// Optional testing hook executed in `waitForAdmittedDeliveriesToEnd` strictly between observing
    /// `remaining > 0` and checking the deadline.
    internal var testingHookBetweenCountAndDeadline: (@Sendable () -> Void)?

    public init(
        externalGateEnabled: Bool = true,
        statsCacheLifetimeNs: UInt64 = LinkAudioAuthorization.defaultStatsCacheLifetimeNs,
        quiesceTimeoutNs: UInt64 = LinkAudioAuthorization.defaultRevocationQuiesceTimeoutNs,
        onQuiesceTimeout: (@Sendable (RevocationQuiesceResult) -> Void)? = nil,
        monotonicClockNs: @escaping @Sendable () -> UInt64 = LinkAudioAuthorization.defaultMonotonicClockNs
    ) {
        self.statsCacheLifetimeNs = statsCacheLifetimeNs
        self.quiesceTimeoutNs = quiesceTimeoutNs
        self.monotonicClockNs = monotonicClockNs
        self.lock = OSAllocatedUnfairLock(initialState: ControlState(
            externalGateEnabled: externalGateEnabled,
            onQuiesceTimeout: onQuiesceTimeout
        ))
    }

    // MARK: - Lock-free, allocation-free audio-thread API

    /// Raw pointer to the atomic authorization word for real-time audio callbacks.
    internal var rawWordPointer: UnsafeMutablePointer<Int64> {
        word.rawStoragePointer
    }

    /// Raw pointer to the lock-free admitted-deliveries counter for real-time audio callbacks.
    internal var rawAdmittedDeliveriesPointer: UnsafeMutablePointer<Int32> {
        admittedDeliveriesCounter.rawStoragePointer
    }

    /// Leaf atomic storage objects retained by an active `CaptureFanOutSlot` until its lease
    /// drains, preventing any UAF if a stalled callback wakes up late after link teardown.
    internal var retainedAtomicBoxes: [AnyObject] {
        [word, admittedDeliveriesCounter]
    }

    internal var revocationState: RevocationState {
        lock.withLock { $0.revocationState }
    }

    internal var isRevocationDraining: Bool {
        lock.withLock { $0.revocationState == .closedDraining }
    }

    internal var hasPendingWorkQueueRevocation: Bool {
        lock.withLock { $0.pendingWorkQueueRevocationEpoch != 0 }
    }

    /// Begins an asynchronous revocation whose quiescence and invalidation publication are
    /// serialized on `RTCLink.workQueue` ahead of any reauthorization.
    /// Immediately closes `word`, advances epoch + freshness deadline, clears verification,
    /// sets `.closedDraining` if admitted capture callbacks are active, and records
    /// `pendingWorkQueueRevocationEpoch` so no polling or verification can reauthorize before
    /// the `workQueue` revocation step completes quiescence and publishes its invalidation notice.
    internal func beginRevocationForWorkQueue() -> (epoch: UInt64, wasVerified: Bool, freshnessDeadlineNs: UInt64) {
        lock.withLock { state in
            let nowNs = monotonicClockNs()
            let curWord = word.load()
            let curEpoch = UInt64(bitPattern: curWord) >> 1
            let wasVerified = !state.permanentlyRevoked
                && state.verifiedEpoch != 0
                && state.verifiedEpoch == curEpoch

            if nowNs > state.lastRevocationMonotonicNs {
                state.lastRevocationMonotonicNs = nowNs
            }
            let deadline = saturatingDeadline(from: nowNs)
            if deadline > state.freshnessDeadlineNs {
                state.freshnessDeadlineNs = deadline
            }
            state.verifiedEpoch = 0
            state.verifiedCollectionRequestNs = 0

            let nextEpoch = curEpoch &+ 1
            word.store(Int64(bitPattern: nextEpoch << 1)) // openBit = 0 immediately!
            let admitted = admittedDeliveriesCounter.load()

            if state.permanentlyRevoked || state.revocationState == .failedClosed {
                state.revocationState = .failedClosed
                state.drainingEpoch = 0
                state.pendingWorkQueueRevocationEpoch = 0
            } else {
                state.pendingWorkQueueRevocationEpoch = nextEpoch
                if admitted > 0 {
                    state.revocationState = .closedDraining
                    state.drainingEpoch = nextEpoch
                } else {
                    state.revocationState = .closed
                    state.drainingEpoch = 0
                }
            }
            return (nextEpoch, wasVerified, state.freshnessDeadlineNs)
        }
    }

    public var admittedDeliveriesCount: Int32 {
        admittedDeliveriesCounter.load()
    }

    public var quiesceTimeoutCount: Int64 {
        quiesceTimeoutCounter.load()
    }

    @inline(__always)
    public func loadWord() -> Int64 {
        word.load()
    }

    @inline(__always)
    public var isOpen: Bool {
        (word.load() & 1) != 0
    }

    public var currentEpoch: UInt64 {
        UInt64(bitPattern: word.load()) >> 1
    }

    public var currentGeneration: UInt64 {
        currentEpoch
    }

    public var lastRevocationMonotonicNs: UInt64 {
        lock.withLock { $0.lastRevocationMonotonicNs }
    }

    public var freshnessDeadlineNs: UInt64 {
        lock.withLock { $0.freshnessDeadlineNs }
    }

    public var isPermanentlyRevoked: Bool {
        lock.withLock { $0.permanentlyRevoked }
    }

    /// True iff positive verification currently holds for `currentEpoch` (and not permanently revoked).
    public var isBoundaryVerified: Bool {
        lock.withLock { state in
            guard !state.permanentlyRevoked else { return false }
            let curEpoch = UInt64(bitPattern: word.load()) >> 1
            return state.verifiedEpoch != 0 && state.verifiedEpoch == curEpoch
        }
    }

    public var isExternalGateEnabled: Bool {
        lock.withLock { $0.externalGateEnabled }
    }

    public var latestExternalGateSequence: UInt64 {
        lock.withLock { $0.latestExternalGateSeq }
    }

    public var appliedExternalGateSequence: UInt64 {
        lock.withLock { $0.appliedExternalGateSeq }
    }

    /// Mints a monotonic statistics collection token under `lock` right before dispatching a query.
    public func beginStatisticsCollection() -> StatisticsCollectionToken {
        lock.withLock { state in
            let epoch = UInt64(bitPattern: word.load()) >> 1
            let nowNs = monotonicClockNs()
            return StatisticsCollectionToken(
                epoch: epoch,
                requestedAtMonotonicNs: nowNs,
                freshnessDeadlineNs: state.freshnessDeadlineNs
            )
        }
    }

    /// Remaining monotonic nanoseconds before a new collection can satisfy the cache lifetime barrier.
    public func remainingFreshnessWaitNs() -> UInt64 {
        lock.withLock { state in
            let nowNs = monotonicClockNs()
            if nowNs > state.freshnessDeadlineNs { return 0 }
            let diff = state.freshnessDeadlineNs - nowNs
            return diff == UInt64.max ? UInt64.max : (diff + 1)
        }
    }

    private func saturatingDeadline(from nowNs: UInt64) -> UInt64 {
        let (sum, overflow) = nowNs.addingReportingOverflow(statsCacheLifetimeNs)
        return overflow ? UInt64.max : sum
    }

    // MARK: - Control-side bounded quiescence for already-admitted deliveries

    /// Waits on the control side (NEVER on an audio thread and NEVER holding `lock`) until all
    /// capture deliveries already admitted before revocation have ended, bounded by `timeoutNs`.
    /// Reloads the admitted counter after observing deadline expiry.
    /// If the bound is exceeded with callbacks still admitted, increments `quiesceTimeoutCount`,
    /// logs an error, and invokes `onQuiesceTimeout` rather than deadlocking the control side.
    @discardableResult
    public func waitForAdmittedDeliveriesToEnd(timeoutNs: UInt64? = nil) -> RevocationQuiesceResult {
        waitForAdmittedDeliveriesToEndInternal(timeoutNs: timeoutNs, isInterrupted: nil)
    }

    @discardableResult
    internal func waitForAdmittedDeliveriesToEndInternal(
        timeoutNs: UInt64? = nil,
        isInterrupted: (() -> Bool)? = nil
    ) -> RevocationQuiesceResult {
        let boundNs = timeoutNs ?? quiesceTimeoutNs
        let outcome = rtWaitUntilZero(
            readCount: { self.admittedDeliveriesCounter.load() },
            timeoutNs: boundNs,
            isInterrupted: isInterrupted,
            testingHookBetweenCountAndDeadline: testingHookBetweenCountAndDeadline
        )
        switch outcome {
        case .drained(let waitedNs):
            return RevocationQuiesceResult(
                completed: true,
                exceededTimeout: false,
                waitedNs: waitedNs,
                remainingAdmitted: 0
            )
        case .interrupted(let waitedNs, let remaining):
            return RevocationQuiesceResult(
                completed: false,
                exceededTimeout: false,
                waitedNs: waitedNs,
                remainingAdmitted: remaining
            )
        case .timedOut(let elapsed, let remaining):
            quiesceTimeoutCounter.addAndFetch(1)
            let result = RevocationQuiesceResult(
                completed: false,
                exceededTimeout: true,
                waitedNs: elapsed,
                remainingAdmitted: remaining
            )
            Self.logger.error(
                "Revocation quiesce bound exceeded: waitedMs=\(Double(elapsed) / 1_000_000.0, privacy: .public) remaining=\(remaining, privacy: .public)"
            )
            let reporter = lock.withLock { $0.onQuiesceTimeout }
            reporter?(result)
            return result
        }
    }

    /// Completes bounded control-side quiescence for `expectedEpoch`:
    /// - While admitted callbacks have not ended, state remains `.closedDraining` and authorization
    ///   cannot be reopened.
    /// - If admitted callbacks end within `quiesceTimeoutNs`, transitions `.closedDraining` -> `.closed`
    ///   (provided no newer revocation or permanent close superseded `expectedEpoch`).
    /// - If the 100 ms bound is exceeded, fails closed permanently (`.failedClosed`, `permanentlyRevoked = true`)
    ///   so this authorization can never open again.
    @discardableResult
    internal func completeRevocationQuiescence(
        forEpoch expectedEpoch: UInt64,
        clearsWorkQueueRevocation: Bool = false,
        timeoutNs: UInt64? = nil,
        interruptOnPermanentClose: Bool = true
    ) -> RevocationQuiesceResult {
        let isInterrupted: (() -> Bool)? = interruptOnPermanentClose
            ? { self.lock.withLock { $0.permanentlyRevoked } }
            : nil
        let qRes = waitForAdmittedDeliveriesToEndInternal(timeoutNs: timeoutNs, isInterrupted: isInterrupted)
        lock.withLock { state in
            if qRes.exceededTimeout {
                let curEpoch = UInt64(bitPattern: word.load()) >> 1
                let nextEpoch = curEpoch &+ 1
                state.permanentlyRevoked = true
                state.externalGateEnabled = false
                state.latestExternalGateSeq &+= 1
                state.appliedExternalGateSeq = state.latestExternalGateSeq
                state.verifiedEpoch = 0
                state.verifiedCollectionRequestNs = 0
                state.revocationState = .failedClosed
                state.drainingEpoch = 0
                state.pendingWorkQueueRevocationEpoch = 0
                word.store(Int64(bitPattern: nextEpoch << 1))
                return
            }

            guard !state.permanentlyRevoked, state.revocationState != .failedClosed else {
                state.revocationState = .failedClosed
                state.drainingEpoch = 0
                state.pendingWorkQueueRevocationEpoch = 0
                return
            }

            // Clear the pending workQueue invalidation marker whenever its exact workQueue handler
            // finishes quiescence, even if `setGate(false)` advanced `curEpoch` in the meantime.
            if clearsWorkQueueRevocation && state.pendingWorkQueueRevocationEpoch == expectedEpoch {
                state.pendingWorkQueueRevocationEpoch = 0
            }

            let curEpoch = UInt64(bitPattern: word.load()) >> 1
            if curEpoch == expectedEpoch && admittedDeliveriesCounter.load() <= 0 {
                if state.revocationState == .closedDraining {
                    state.revocationState = .closed
                }
                if state.drainingEpoch == expectedEpoch {
                    state.drainingEpoch = 0
                }
            }
        }
        return qRes
    }

    // MARK: - Revocation (safe from ANY thread, at once)

    /// Immediately revokes audio authorization from any thread:
    /// starts a new monotonic epoch (`openBit = 0`, `epoch += 1`), discards outstanding collections,
    /// advances `freshnessDeadlineNs` to at least `monotonicClockNs() + statsCacheLifetimeNs`,
    /// clears verification state, enters `.closedDraining` while admitted capture deliveries have
    /// not yet ended, and (when `quiesce == true`) waits boundedly on the control side until all
    /// admitted deliveries end (-> `.closed`) or fails closed permanently on timeout (-> `.failedClosed`).
    @discardableResult
    public func revoke(
        permanent: Bool = false,
        quiesce: Bool = true
    ) -> (epoch: UInt64, wasVerified: Bool, freshnessDeadlineNs: UInt64, quiesce: RevocationQuiesceResult) {
        let rev: (epoch: UInt64, wasVerified: Bool, freshnessDeadlineNs: UInt64, admittedAtRevoke: Int32) = lock.withLock { state in
            let nowNs = monotonicClockNs()
            let curWord = word.load()
            let curEpoch = UInt64(bitPattern: curWord) >> 1
            let wasVerified = !state.permanentlyRevoked
                && state.verifiedEpoch != 0
                && state.verifiedEpoch == curEpoch

            if nowNs > state.lastRevocationMonotonicNs {
                state.lastRevocationMonotonicNs = nowNs
            }
            let deadline = saturatingDeadline(from: nowNs)
            if deadline > state.freshnessDeadlineNs {
                state.freshnessDeadlineNs = deadline
            }
            state.verifiedEpoch = 0
            state.verifiedCollectionRequestNs = 0

            let nextEpoch = curEpoch &+ 1
            let desired = Int64(bitPattern: nextEpoch << 1) // openBit = 0
            word.store(desired)
            // Dekker barrier: word.store completed before observing admittedDeliveriesCounter.
            let admitted = admittedDeliveriesCounter.load()

            if permanent || state.permanentlyRevoked {
                state.permanentlyRevoked = true
                state.externalGateEnabled = false
                state.latestExternalGateSeq &+= 1
                state.appliedExternalGateSeq = state.latestExternalGateSeq
                state.revocationState = .failedClosed
                state.drainingEpoch = 0
                state.pendingWorkQueueRevocationEpoch = 0
            } else if admitted > 0 || quiesce {
                state.revocationState = .closedDraining
                state.drainingEpoch = nextEpoch
                state.pendingWorkQueueRevocationEpoch = 0
            } else {
                state.revocationState = .closed
                state.drainingEpoch = 0
                state.pendingWorkQueueRevocationEpoch = 0
            }
            return (nextEpoch, wasVerified, state.freshnessDeadlineNs, max(0, admitted))
        }
        let quiesceResult: RevocationQuiesceResult
        if quiesce {
            quiesceResult = completeRevocationQuiescence(
                forEpoch: rev.epoch,
                interruptOnPermanentClose: !permanent
            )
        } else {
            quiesceResult = RevocationQuiesceResult(
                completed: rev.admittedAtRevoke <= 0,
                exceededTimeout: false,
                waitedNs: 0,
                remainingAdmitted: rev.admittedAtRevoke
            )
        }
        return (rev.epoch, rev.wasVerified, rev.freshnessDeadlineNs, quiesceResult)
    }

    // MARK: - Opening (MUST be called strictly from a serialized step on `workQueue`)

    /// Attempts to authorize this link with evidence from `collection`.
    /// Discards any collection from an older epoch (outstanding collection across revocation),
    /// refuses to reopen while `.closedDraining` (admitted callbacks still draining),
    /// and rejects any collection requested before the monotonic statistics cache lifetime elapsed.
    @discardableResult
    public func tryAuthorizeOnWorkQueue(
        collection: StatisticsCollectionToken
    ) -> CommitResult {
        lock.withLock { state in
            guard !state.permanentlyRevoked, state.revocationState != .failedClosed else {
                return .permanentlyClosed
            }
            guard state.revocationState != .closedDraining,
                  state.pendingWorkQueueRevocationEpoch == 0 else {
                return .staleEpoch
            }
            let curWord = word.load()
            let curEpoch = UInt64(bitPattern: curWord) >> 1
            guard curEpoch == collection.epoch else {
                return .staleEpoch
            }
            guard collection.requestedAtMonotonicNs > state.freshnessDeadlineNs else {
                let nowNs = monotonicClockNs()
                let waitNs: UInt64
                if nowNs > state.freshnessDeadlineNs {
                    waitNs = 0
                } else {
                    let diff = state.freshnessDeadlineNs - nowNs
                    waitNs = diff == UInt64.max ? UInt64.max : (diff + 1)
                }
                return .staleCache(remainingWaitNs: waitNs)
            }

            // Require zero admitted capture callbacks when transitioning from closed to open,
            // while permitting valid same-epoch statistics updates while already open.
            let isAlreadyOpen = (curWord & 1) != 0 && state.revocationState == .open
            if !isAlreadyOpen {
                guard admittedDeliveriesCounter.load() <= 0 else {
                    return .staleEpoch
                }
            }

            let wasAlreadyVerified = (state.verifiedEpoch == curEpoch)
            state.verifiedEpoch = curEpoch
            state.verifiedCollectionRequestNs = collection.requestedAtMonotonicNs

            guard state.externalGateEnabled else {
                return .authorized(newlyVerified: !wasAlreadyVerified, opened: false)
            }

            let openWord = Int64(bitPattern: (curEpoch << 1) | 1)
            if word.load() == openWord {
                state.revocationState = .open
                return .authorized(newlyVerified: !wasAlreadyVerified, opened: true)
            }
            let closedExpected = Int64(bitPattern: curEpoch << 1)
            if word.compareExchange(expected: closedExpected, desired: openWord) {
                state.revocationState = .open
                return .authorized(newlyVerified: !wasAlreadyVerified, opened: true)
            }

            // Concurrent revocation advanced epoch.
            state.verifiedEpoch = 0
            state.verifiedCollectionRequestNs = 0
            return .staleEpoch
        }
    }

    // MARK: - External gate intent

    /// Phase 1 (synchronous on caller thread): allocates the next monotonic external-gate sequence.
    /// When `open == false`, sets intent (`externalGateEnabled = false`), sequence
    /// (`latestExternalGateSeq` & `appliedExternalGateSeq`), monotonic freshness deadline, the
    /// closed atomic word, and `.closedDraining` (if admitted callbacks exist) ALL in ONE critical section.
    public func beginExternalGateChange(_ open: Bool) -> (sequence: UInt64, entryEpoch: UInt64) {
        lock.withLock { state in
            state.latestExternalGateSeq &+= 1
            let seq = state.latestExternalGateSeq
            let curEpoch = UInt64(bitPattern: word.load()) >> 1
            if !open {
                state.externalGateEnabled = false
                state.appliedExternalGateSeq = seq
                let nowNs = monotonicClockNs()
                if nowNs > state.lastRevocationMonotonicNs {
                    state.lastRevocationMonotonicNs = nowNs
                }
                let deadline = saturatingDeadline(from: nowNs)
                if deadline > state.freshnessDeadlineNs {
                    state.freshnessDeadlineNs = deadline
                }
                let nextEpoch = curEpoch &+ 1
                word.store(Int64(bitPattern: nextEpoch << 1)) // openBit = 0 immediately!
                // Require fresh verification before any later open after a revocation.
                state.verifiedEpoch = 0
                state.verifiedCollectionRequestNs = 0
                if state.permanentlyRevoked || state.revocationState == .failedClosed {
                    state.revocationState = .failedClosed
                    state.drainingEpoch = 0
                } else if admittedDeliveriesCounter.load() > 0 {
                    state.revocationState = .closedDraining
                    state.drainingEpoch = nextEpoch
                } else {
                    state.revocationState = .closed
                    state.drainingEpoch = 0
                }
                return (seq, nextEpoch)
            }
            return (seq, curEpoch)
        }
    }

    /// Phase 2 (MUST be called strictly from a serialized step on `workQueue`):
    /// - For a close (`open == false`): intent, sequence, and word were already committed atomically
    ///   in `beginExternalGateChange(false)`; returns `true` iff this close is still the latest request.
    /// - For an open (`open == true`): applied ONLY IF `sequence == latestExternalGateSeq` and not
    ///   `.failedClosed` / `.closedDraining`. Any pending open superseded by a close is dead.
    @discardableResult
    public func applyExternalGateOnWorkQueue(
        sequence: UInt64,
        open: Bool,
        entryEpoch: UInt64
    ) -> Bool {
        lock.withLock { state in
            guard sequence == state.latestExternalGateSeq else {
                // Superseded by a newer issued request (e.g. a close issued after this open): dead!
                return false
            }

            if !open {
                // Intent (`externalGateEnabled = false`), sequence, and word were already set
                // atomically in `beginExternalGateChange(false)`.
                return true
            }

            guard !state.permanentlyRevoked, state.revocationState != .failedClosed else {
                return false
            }
            state.appliedExternalGateSeq = sequence
            state.externalGateEnabled = true

            // Opening audio bit 0 requires quiescence complete (not draining or pending workQueue
            // invalidation) AND positive verification for the current epoch from a post-cache collection.
            guard state.revocationState != .closedDraining,
                  state.pendingWorkQueueRevocationEpoch == 0,
                  admittedDeliveriesCounter.load() <= 0 else {
                return true
            }
            let curWord = word.load()
            let curEpoch = UInt64(bitPattern: curWord) >> 1
            guard state.verifiedEpoch == curEpoch,
                  state.verifiedCollectionRequestNs > state.freshnessDeadlineNs else {
                return true
            }
            let openWord = Int64(bitPattern: (curEpoch << 1) | 1)
            if word.load() == openWord {
                state.revocationState = .open
                return true
            }
            let closedExpected = Int64(bitPattern: curEpoch << 1)
            if word.compareExchange(expected: closedExpected, desired: openWord) {
                state.revocationState = .open
            }
            return true
        }
    }
}
