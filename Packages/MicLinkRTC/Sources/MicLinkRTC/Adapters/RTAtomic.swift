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

/// Lock-free, allocation-free real-time callback lease.
///
/// Audio threads call `tryEnter()` / `exit()` with zero locks and zero allocations.
/// Control threads call `deactivateAndQuiesce()` to atomically close entry and wait
/// until every in-flight audio callback has exited before mutating or releasing
/// callback targets (such as WebRTC's `deliverRecordedData` or `getPlayoutData` blocks).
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

    /// Atomically closes entry and waits until all currently executing callbacks exit.
    /// Safe to call repeatedly and from any control thread (never from inside an active lease).
    func deactivateAndQuiesce() {
        word.fetchAnd(~UInt32(bitPattern: Self.activeBit))
        var spins: UInt32 = 0
        while (word.load() & Self.countMask) != 0 {
            spins &+= 1
            if spins < 64 {
                sched_yield()
            } else {
                usleep(50)
            }
        }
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

/// Transfers non-Sendable Objective-C WebRTC objects across verified serialized/synchronized boundaries.
struct RTUncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
