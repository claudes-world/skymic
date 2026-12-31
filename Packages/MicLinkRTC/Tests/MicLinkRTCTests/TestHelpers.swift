// SPDX-License-Identifier: MIT

import CMicLinkRT
import Darwin
import Foundation

/// Test-only sequentially consistent atomic wrappers backed by CMicLinkRT.
final class RTAtomicInt32: @unchecked Sendable {
    private let storage: CMicAtomicInt32Ref
    init(_ initialValue: Int32 = 0) { storage = cmic_atomic_i32_create(initialValue) }
    deinit { cmic_atomic_i32_destroy(storage) }
    func load() -> Int32 { cmic_atomic_i32_load(storage) }
    func store(_ newValue: Int32) { cmic_atomic_i32_store(storage, newValue) }
    func compareExchange(expected: Int32, desired: Int32) -> Bool {
        cmic_atomic_i32_cas(storage, expected, desired)
    }
    @discardableResult
    func addAndFetch(_ delta: Int32) -> Int32 { cmic_atomic_i32_add_fetch(storage, delta) }
}

final class RTAtomicInt64: @unchecked Sendable {
    private let storage: CMicAtomicInt64Ref
    init(_ initialValue: Int64 = 0) { storage = cmic_atomic_i64_create(initialValue) }
    deinit { cmic_atomic_i64_destroy(storage) }
    func load() -> Int64 { cmic_atomic_i64_load(storage) }
    func store(_ newValue: Int64) { cmic_atomic_i64_store(storage, newValue) }
    func compareExchange(expected: Int64, desired: Int64) -> Bool {
        cmic_atomic_i64_cas(storage, expected, desired)
    }
    @discardableResult
    func addAndFetch(_ delta: Int64) -> Int64 { cmic_atomic_i64_add_fetch(storage, delta) }
}

struct RTUncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Test-only quiescable lease for synthetic capture/output test doubles.
final class RTQuiescableLease: @unchecked Sendable {
    private let active = RTAtomicInt32(0)
    private let inFlight = RTAtomicInt32(0)

    var isActive: Bool { active.load() != 0 }
    var inFlightCount: Int32 { inFlight.load() }

    func activate() { active.store(1) }
    func deactivate() { active.store(0) }

    func deactivateAndQuiesce() {
        active.store(0)
        var spins: UInt32 = 0
        while inFlight.load() > 0 {
            spins &+= 1
            if spins < 200 { sched_yield() } else { usleep(200) }
        }
    }

    func tryEnter() -> Bool {
        guard active.load() != 0 else { return false }
        _ = inFlight.addAndFetch(1)
        if active.load() != 0 { return true }
        _ = inFlight.addAndFetch(-1)
        return false
    }

    func exit() { _ = inFlight.addAndFetch(-1) }
}

var isSlowMachine: Bool {
    ProcessInfo.processInfo.environment["SKYMIC_SLOW_MACHINE"] == "1"
}

@discardableResult
func waitForCondition(timeoutSeconds: Double = 15.0, pollUs: UInt32 = 1_000, _ predicate: () -> Bool) -> Bool {
    let dl = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutSeconds * 1_000_000_000.0)
    while DispatchTime.now().uptimeNanoseconds < dl {
        if predicate() { return true }
        usleep(pollUs)
    }
    return predicate()
}
