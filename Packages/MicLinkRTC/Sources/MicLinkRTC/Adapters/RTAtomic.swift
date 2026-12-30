// SPDX-License-Identifier: MIT

import Darwin
import Foundation

/// Lock-free, allocation-free 32-bit atomic integer compatible with macOS 14+ and iOS 17+.
/// Storage is heap-allocated once at init and never reallocated.
final class RTAtomicInt32: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Int32>

    init(_ initialValue: Int32 = 0) {
        let ptr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        ptr.initialize(to: initialValue)
        self.storage = ptr
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    var rawStoragePointer: UnsafeMutablePointer<Int32> {
        storage
    }

    @inline(__always)
    func load() -> Int32 {
        OSAtomicAdd32Barrier(0, storage)
    }

    @inline(__always)
    func store(_ newValue: Int32) {
        while true {
            let current = OSAtomicAdd32Barrier(0, storage)
            if OSAtomicCompareAndSwap32Barrier(current, newValue, storage) {
                return
            }
        }
    }

    @inline(__always)
    func compareExchange(expected: Int32, desired: Int32) -> Bool {
        OSAtomicCompareAndSwap32Barrier(expected, desired, storage)
    }

    /// Atomically adds `delta` and returns the NEW value.
    @discardableResult
    @inline(__always)
    func addAndFetch(_ delta: Int32) -> Int32 {
        OSAtomicAdd32Barrier(delta, storage)
    }

    /// Atomically ANDs with `mask` and returns the PREVIOUS value.
    @discardableResult
    @inline(__always)
    func fetchAnd(_ mask: UInt32) -> Int32 {
        OSAtomicAnd32OrigBarrier(mask, UnsafeMutablePointer<UInt32>(OpaquePointer(storage)))
    }

    /// Atomically ORs with `mask` and returns the PREVIOUS value.
    @discardableResult
    @inline(__always)
    func fetchOr(_ mask: UInt32) -> Int32 {
        OSAtomicOr32OrigBarrier(mask, UnsafeMutablePointer<UInt32>(OpaquePointer(storage)))
    }
}

/// Lock-free, allocation-free 64-bit atomic integer compatible with macOS 14+ and iOS 17+.
final class RTAtomicInt64: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Int64>

    init(_ initialValue: Int64 = 0) {
        let ptr = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        ptr.initialize(to: initialValue)
        self.storage = ptr
    }

    deinit {
        storage.deinitialize(count: 1)
        storage.deallocate()
    }

    var rawStoragePointer: UnsafeMutablePointer<Int64> {
        storage
    }

    @inline(__always)
    func load() -> Int64 {
        OSAtomicAdd64Barrier(0, storage)
    }

    @inline(__always)
    func store(_ newValue: Int64) {
        while true {
            let current = OSAtomicAdd64Barrier(0, storage)
            if OSAtomicCompareAndSwap64Barrier(current, newValue, storage) {
                return
            }
        }
    }

    @inline(__always)
    func compareExchange(expected: Int64, desired: Int64) -> Bool {
        OSAtomicCompareAndSwap64Barrier(expected, desired, storage)
    }

    /// Atomically adds `delta` and returns the NEW value.
    @discardableResult
    @inline(__always)
    func addAndFetch(_ delta: Int64) -> Int64 {
        OSAtomicAdd64Barrier(delta, storage)
    }
}

/// Outcome of the single shared control-side quiescence wait (`rtWaitUntilZero`).
internal enum RTQuiesceWaitOutcome: Equatable, Sendable {
    case drained(waitedNs: UInt64)
    case timedOut(waitedNs: UInt64, remaining: Int32)
    case interrupted(waitedNs: UInt64, remaining: Int32)
}

/// Single shared control-side wait loop for an atomic in-flight/admitted counter to reach zero.
/// Used by `RTQuiescableLease`, `LinkAudioAuthorization`, and `CaptureAudioGate` (never called
/// on a real-time audio thread).
///
/// Always reloads `readCount()` AFTER observing deadline expiry or interruption
/// so a scheduling pause between the initial read and deadline check cannot falsely declare timeout
/// after the callback has already exited.
internal func rtWaitUntilZero(
    readCount: () -> Int32,
    timeoutNs: UInt64? = nil,
    isInterrupted: (() -> Bool)? = nil,
    clockNs: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
    testingHookBetweenCountAndDeadline: (() -> Void)? = nil
) -> RTQuiesceWaitOutcome {
    let startNs = clockNs()
    var spins: UInt32 = 0
    while true {
        let remaining = readCount()
        if remaining <= 0 {
            return .drained(waitedNs: clockNs() &- startNs)
        }
        testingHookBetweenCountAndDeadline?()
        if isInterrupted?() == true {
            let recheck = readCount()
            let elapsed = clockNs() &- startNs
            if recheck <= 0 {
                return .drained(waitedNs: elapsed)
            }
            return .interrupted(waitedNs: elapsed, remaining: recheck)
        }
        if let boundNs = timeoutNs {
            let elapsed = clockNs() &- startNs
            if elapsed >= boundNs {
                let recheck = readCount()
                if recheck <= 0 {
                    return .drained(waitedNs: clockNs() &- startNs)
                }
                return .timedOut(waitedNs: elapsed, remaining: recheck)
            }
        }
        spins &+= 1
        if spins < 64 {
            sched_yield()
        } else {
            usleep(100)
        }
    }
}

/// Lock-free, allocation-free real-time callback lease.
///
/// Audio threads call `tryEnter()` / `exit()` with zero locks and zero allocations.
/// Control threads call `deactivateAndQuiesce(timeoutNs:isInterrupted:)` to atomically close
/// entry and wait until every in-flight audio callback has exited (or until bounded/interrupted)
/// before mutating or releasing callback targets (such as WebRTC's `deliverRecordedData` or
/// `getPlayoutData` blocks).
final class RTQuiescableLease: @unchecked Sendable {
    private static let activeBit: Int32 = Int32(bitPattern: 0x8000_0000)
    private static let countMask: Int32 = 0x7FFF_FFFF

    private let word = RTAtomicInt32(0)

    var isActive: Bool {
        (word.load() & Self.activeBit) != 0
    }

    var inFlightCount: Int32 {
        word.load() & Self.countMask
    }

    /// Opens the lease so real-time callbacks may enter.
    /// Caller must have completed all target mutations before calling `activate()`.
    func activate() {
        word.fetchOr(UInt32(bitPattern: Self.activeBit))
    }

    /// Atomically closes entry without waiting for in-flight callbacks to exit.
    /// Used when failing closed after a quiescence timeout so teardown never deadlocks
    /// on a stalled callback while still blocking all future entries immediately.
    func deactivate() {
        word.fetchAnd(~UInt32(bitPattern: Self.activeBit))
    }

    /// Atomically closes entry and waits via `rtWaitUntilZero` until all currently executing
    /// callbacks exit, `timeoutNs` expires, or `isInterrupted()` becomes true.
    /// Returns `true` iff `inFlightCount` drained to zero.
    @discardableResult
    func deactivateAndQuiesce(
        timeoutNs: UInt64? = nil,
        isInterrupted: (() -> Bool)? = nil
    ) -> Bool {
        deactivate()
        if case .drained = rtWaitUntilZero(
            readCount: { self.inFlightCount },
            timeoutNs: timeoutNs,
            isInterrupted: isInterrupted
        ) {
            return true
        }
        return false
    }

    /// Real-time thread entry. Returns `true` if a lease was acquired (caller MUST call `exit()`).
    /// Zero locks, zero allocations.
    @inline(__always)
    func tryEnter() -> Bool {
        while true {
            let current = word.load()
            if (current & Self.activeBit) == 0 {
                return false
            }
            let count = current & Self.countMask
            if count == Self.countMask {
                return false
            }
            let desired = (current & Self.activeBit) | (count &+ 1)
            if word.compareExchange(expected: current, desired: desired) {
                return true
            }
        }
    }

    /// Real-time thread exit. Zero locks, zero allocations.
    @inline(__always)
    func exit() {
        word.addAndFetch(-1)
    }
}

/// Explicit R1 lifecycle state for capture and playout adapters/slots:
/// `.installed` -> `.retired` (one atomic step, no lock/queue) -> `.reclaimed` (background reclaimer).
internal enum AdapterLifecycleState: Int32, Equatable, Sendable {
    case installed = 0
    case retired = 1
    case reclaimed = 2
}

/// Transfers non-Sendable Objective-C WebRTC objects across verified serialized/synchronized boundaries.
struct RTUncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
