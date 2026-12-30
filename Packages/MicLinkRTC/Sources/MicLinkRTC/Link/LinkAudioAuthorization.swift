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

    /// Optional testing hook executed right before the open CAS (strictly for deterministic tests).
    internal var testingHookBeforeOpenCAS: (@Sendable (UInt64) -> Void)?
    /// Optional testing hook executed between external-gate sequence allocation and serialized application.
    internal var testingHookBeforeApplyExternalGate: (@Sendable (UInt64, Bool) -> Void)?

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
    /// If the bound is exceeded, increments `quiesceTimeoutCount`, logs an error, and invokes
    /// `onQuiesceTimeout` rather than deadlocking the control side.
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
                    "Revocation quiesce bound exceeded: waitedMs=\(Double(elapsed) / 1_000_000.0, privacy: .public) remaining=\(remaining, privacy: .public)"
                )
                let reporter = lock.withLock { $0.onQuiesceTimeout }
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

    // MARK: - Revocation (safe from ANY thread, at once)

    /// Immediately revokes audio authorization from any thread:
    /// starts a new monotonic epoch (`openBit = 0`, `epoch += 1`), discards outstanding collections,
    /// advances `freshnessDeadlineNs` to at least `monotonicClockNs() + statsCacheLifetimeNs`,
    /// clears verification state, and (when `quiesce == true`) waits boundedly on the control side
    /// until all deliveries already admitted have ended before declaring revocation complete.
    @discardableResult
    public func revoke(
        permanent: Bool = false,
        quiesce: Bool = true
    ) -> (epoch: UInt64, wasVerified: Bool, freshnessDeadlineNs: UInt64, quiesce: RevocationQuiesceResult) {
        let rev: (epoch: UInt64, wasVerified: Bool, freshnessDeadlineNs: UInt64) = lock.withLock { state in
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
            if permanent {
                state.permanentlyRevoked = true
                state.externalGateEnabled = false
                state.latestExternalGateSeq &+= 1
                state.appliedExternalGateSeq = state.latestExternalGateSeq
            }
            state.verifiedEpoch = 0
            state.verifiedCollectionRequestNs = 0

            let nextEpoch = curEpoch &+ 1
            let desired = Int64(bitPattern: nextEpoch << 1) // openBit = 0
            word.store(desired)
            return (nextEpoch, wasVerified, state.freshnessDeadlineNs)
        }
        let quiesceResult: RevocationQuiesceResult
        if quiesce {
            quiesceResult = waitForAdmittedDeliveriesToEnd()
        } else {
            let remaining = admittedDeliveriesCounter.load()
            quiesceResult = RevocationQuiesceResult(
                completed: remaining <= 0,
                exceededTimeout: false,
                waitedNs: 0,
                remainingAdmitted: max(0, remaining)
            )
        }
        return (rev.epoch, rev.wasVerified, rev.freshnessDeadlineNs, quiesceResult)
    }

    // MARK: - Opening (MUST be called strictly from a serialized step on `workQueue`)

    /// Attempts to authorize this link with evidence from `collection`.
    /// Discards any collection from an older epoch (outstanding collection across revocation)
    /// and rejects any collection requested before the monotonic statistics cache lifetime elapsed.
    @discardableResult
    public func tryAuthorizeOnWorkQueue(
        collection: StatisticsCollectionToken
    ) -> CommitResult {
        lock.withLock { state in
            guard !state.permanentlyRevoked else {
                return .permanentlyClosed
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

            let wasAlreadyVerified = (state.verifiedEpoch == curEpoch)
            state.verifiedEpoch = curEpoch
            state.verifiedCollectionRequestNs = collection.requestedAtMonotonicNs

            guard state.externalGateEnabled else {
                return .authorized(newlyVerified: !wasAlreadyVerified, opened: false)
            }

            testingHookBeforeOpenCAS?(curEpoch)

            let openWord = Int64(bitPattern: (curEpoch << 1) | 1)
            if word.load() == openWord {
                return .authorized(newlyVerified: !wasAlreadyVerified, opened: true)
            }
            let closedExpected = Int64(bitPattern: curEpoch << 1)
            if word.compareExchange(expected: closedExpected, desired: openWord) {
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
    /// (`latestExternalGateSeq` & `appliedExternalGateSeq`), monotonic freshness deadline, and the
    /// closed atomic word ALL in ONE critical section:
    /// - Fresh statistics processed before the queued `workQueue` step see `externalGateEnabled == false`
    ///   and can NEVER reopen audio.
    /// - Any pending open issued before this close now has `sequence < latestExternalGateSeq` and is dead.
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
                return (seq, nextEpoch)
            }
            return (seq, curEpoch)
        }
    }

    /// Phase 2 (MUST be called strictly from a serialized step on `workQueue`):
    /// - For a close (`open == false`): intent, sequence, and word were already committed atomically
    ///   in `beginExternalGateChange(false)`; returns `true` iff this close is still the latest request.
    /// - For an open (`open == true`): applied ONLY IF `sequence == latestExternalGateSeq`.
    ///   Any pending open superseded by a close or any newer request is dead and changes NOTHING.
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

            guard !state.permanentlyRevoked else {
                return false
            }
            state.appliedExternalGateSeq = sequence
            state.externalGateEnabled = true

            // Opening audio bit 0 requires positive verification for the current epoch
            // from a collection requested strictly after `freshnessDeadlineNs`.
            let curWord = word.load()
            let curEpoch = UInt64(bitPattern: curWord) >> 1
            guard state.verifiedEpoch == curEpoch,
                  state.verifiedCollectionRequestNs > state.freshnessDeadlineNs else {
                return true
            }
            testingHookBeforeOpenCAS?(curEpoch)
            let openWord = Int64(bitPattern: (curEpoch << 1) | 1)
            if word.load() == openWord {
                return true
            }
            let closedExpected = Int64(bitPattern: curEpoch << 1)
            _ = word.compareExchange(expected: closedExpected, desired: openWord)
            return true
        }
    }
}
