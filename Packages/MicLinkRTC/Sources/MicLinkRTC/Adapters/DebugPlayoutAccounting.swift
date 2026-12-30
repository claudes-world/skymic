// SPDX-License-Identifier: MIT

#if DEBUG
import Darwin
import Foundation
import MicLinkCore
import os

/// DEBUG-only independent process-wide atomic counters for playout routing and render leases.
/// Compiled out completely in Release builds.
public struct PlayoutResourceCounters: Equatable, Sendable {
    public let installedRouterPulls: Int
    public let maxInstalledRouterPulls: Int
    public let activeDeviceRenderLeases: Int
    public let maxActiveDeviceRenderLeases: Int
    public let activeDrainThreads: Int
    public let maxActiveDrainThreads: Int
    public let concurrentDevicePulls: Int
    public let maxConcurrentDevicePulls: Int
}

internal final class PlayoutResourceAccounting: @unchecked Sendable {
    static let shared = PlayoutResourceAccounting()

    private struct ControlState {
        var installedRouterPulls: Int = 0
        var maxInstalledRouterPulls: Int = 0
        var activeDeviceRenderLeases: Int = 0
        var maxActiveDeviceRenderLeases: Int = 0
        var activeDrainThreads: Int = 0
        var maxActiveDrainThreads: Int = 0
    }

    private let lock = OSAllocatedUnfairLock<ControlState>(initialState: ControlState())
    private let concurrentPulls = RTAtomicInt32(0)
    private let maxConcurrentPulls = RTAtomicInt32(0)

    private init() {}

    func routerPullInstalled() {
        lock.withLock { s in
            s.installedRouterPulls += 1
            if s.installedRouterPulls > s.maxInstalledRouterPulls {
                s.maxInstalledRouterPulls = s.installedRouterPulls
            }
        }
    }

    func routerPullUninstalled() {
        lock.withLock { s in
            s.installedRouterPulls = max(0, s.installedRouterPulls - 1)
        }
    }

    func deviceLeaseActivated() {
        lock.withLock { s in
            s.activeDeviceRenderLeases += 1
            if s.activeDeviceRenderLeases > s.maxActiveDeviceRenderLeases {
                s.maxActiveDeviceRenderLeases = s.activeDeviceRenderLeases
            }
        }
    }

    func deviceLeaseDeactivated() {
        lock.withLock { s in
            s.activeDeviceRenderLeases = max(0, s.activeDeviceRenderLeases - 1)
        }
    }

    func drainThreadStarted() {
        lock.withLock { s in
            s.activeDrainThreads += 1
            if s.activeDrainThreads > s.maxActiveDrainThreads {
                s.maxActiveDrainThreads = s.activeDrainThreads
            }
        }
    }

    func drainThreadExited() {
        lock.withLock { s in
            s.activeDrainThreads = max(0, s.activeDrainThreads - 1)
        }
    }

    @inline(__always)
    func enterDevicePull() {
        let now = concurrentPulls.addAndFetch(1)
        while true {
            let curMax = maxConcurrentPulls.load()
            if now <= curMax { break }
            if maxConcurrentPulls.compareExchange(expected: curMax, desired: now) { break }
        }
    }

    @inline(__always)
    func exitDevicePull() {
        _ = concurrentPulls.addAndFetch(-1)
    }

    func snapshot() -> PlayoutResourceCounters {
        let curPulls = Int(max(0, concurrentPulls.load()))
        let maxPulls = Int(max(0, maxConcurrentPulls.load()))
        return lock.withLock { s in
            PlayoutResourceCounters(
                installedRouterPulls: s.installedRouterPulls,
                maxInstalledRouterPulls: s.maxInstalledRouterPulls,
                activeDeviceRenderLeases: s.activeDeviceRenderLeases,
                maxActiveDeviceRenderLeases: s.maxActiveDeviceRenderLeases,
                activeDrainThreads: s.activeDrainThreads,
                maxActiveDrainThreads: s.maxActiveDrainThreads,
                concurrentDevicePulls: curPulls,
                maxConcurrentDevicePulls: maxPulls
            )
        }
    }

    func resetHighWaterMarks() {
        let curPulls = concurrentPulls.load()
        maxConcurrentPulls.store(curPulls)
        lock.withLock { s in
            s.maxInstalledRouterPulls = s.installedRouterPulls
            s.maxActiveDeviceRenderLeases = s.activeDeviceRenderLeases
            s.maxActiveDrainThreads = s.activeDrainThreads
        }
    }
}

/// DEBUG-only real-time lock-free tracker recording the host-monotonic (`CLOCK_UPTIME_RAW`)
/// timestamp of the last microphone audio buffer delivered past the open gate to WebRTC.
internal final class CaptureDebugDeliveryAccounting: @unchecked Sendable {
    static let shared = CaptureDebugDeliveryAccounting()
    private let lastDeliveredHostNs = RTAtomicInt64(0)
    private init() {
        // Resolve dyld lazy binding for clock_gettime_nsec_np off the audio thread.
        _ = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    @inline(__always)
    func recordDeliveredMicPacket() {
        lastDeliveredHostNs.store(Int64(bitPattern: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)))
    }

    func latestHostNs() -> UInt64? {
        let raw = UInt64(bitPattern: lastDeliveredHostNs.load())
        return raw > 0 ? raw : nil
    }

    func reset() {
        lastDeliveredHostNs.store(0)
    }
}

public extension PlayoutRouter {
    /// DEBUG-only independent process-wide atomic playout counters.
    static func resourceCounters() -> PlayoutResourceCounters {
        PlayoutResourceAccounting.shared.snapshot()
    }

    /// DEBUG-only reset of process-wide high-water marks back to live counts.
    static func resetResourceHighWaterMarks() {
        PlayoutResourceAccounting.shared.resetHighWaterMarks()
    }
}

public extension CaptureFanOut {
    /// DEBUG-only host-monotonic timestamp of the last microphone audio packet delivered past the open gate.
    static var debugLastDeliveredMicHostNs: UInt64? {
        CaptureDebugDeliveryAccounting.shared.latestHostNs()
    }

    /// DEBUG-only reset of the last delivered microphone audio packet timestamp.
    static func resetDebugLastDeliveredMicHostNs() {
        CaptureDebugDeliveryAccounting.shared.reset()
    }
}
#endif
