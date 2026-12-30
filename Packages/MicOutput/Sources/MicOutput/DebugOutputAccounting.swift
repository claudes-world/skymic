// SPDX-License-Identifier: MIT

#if DEBUG
import AudioToolbox
import CoreAudio
import Foundation
import MicLinkCore
import os

/// DEBUG-only independent process-wide atomic resource counters for `BlackHoleOutput`
/// (acquired and released at the actual pull-slot, render-callback, and output-unit boundaries).
/// Compiled out completely in Release builds.
public struct OutputResourceCounters: Equatable, Sendable {
    public let installedPulls: Int
    public let maxInstalledPulls: Int
    public let runningOutputUnits: Int
    public let maxRunningOutputUnits: Int
    public let runningCoreAudioUnits: Int
    public let maxRunningCoreAudioUnits: Int
    public let activePullInvocations: Int
    public let maxActivePullInvocations: Int
}

internal final class OutputResourceAccounting: @unchecked Sendable {
    static let shared = OutputResourceAccounting()

    private struct ControlState {
        var installedPulls: Int = 0
        var maxInstalledPulls: Int = 0
        var runningOutputUnits: Int = 0
        var maxRunningOutputUnits: Int = 0
        var runningCoreAudioUnits: Int = 0
        var maxRunningCoreAudioUnits: Int = 0
    }

    private let controlLock = OSAllocatedUnfairLock<ControlState>(initialState: ControlState())
    private let activePullsPtr: UnsafeMutablePointer<Int32>
    private let maxActivePullsPtr: UnsafeMutablePointer<Int32>

    private init() {
        activePullsPtr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        activePullsPtr.initialize(to: 0)
        maxActivePullsPtr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        maxActivePullsPtr.initialize(to: 0)
    }

    deinit {
        activePullsPtr.deinitialize(count: 1)
        activePullsPtr.deallocate()
        maxActivePullsPtr.deinitialize(count: 1)
        maxActivePullsPtr.deallocate()
    }

    func pullInstalled() {
        controlLock.withLock { s in
            s.installedPulls += 1
            if s.installedPulls > s.maxInstalledPulls {
                s.maxInstalledPulls = s.installedPulls
            }
        }
    }

    func pullUninstalled() {
        controlLock.withLock { s in
            s.installedPulls = max(0, s.installedPulls - 1)
        }
    }

    func outputUnitDidStart() {
        controlLock.withLock { s in
            s.runningOutputUnits += 1
            if s.runningOutputUnits > s.maxRunningOutputUnits {
                s.maxRunningOutputUnits = s.runningOutputUnits
            }
        }
    }

    func outputUnitDidStop() {
        controlLock.withLock { s in
            s.runningOutputUnits = max(0, s.runningOutputUnits - 1)
        }
    }

    func coreAudioUnitDidStart() {
        controlLock.withLock { s in
            s.runningCoreAudioUnits += 1
            if s.runningCoreAudioUnits > s.maxRunningCoreAudioUnits {
                s.maxRunningCoreAudioUnits = s.runningCoreAudioUnits
            }
        }
    }

    func coreAudioUnitDidStop() {
        controlLock.withLock { s in
            s.runningCoreAudioUnits = max(0, s.runningCoreAudioUnits - 1)
        }
    }

    @inline(__always)
    func enterPullInvocation() {
        let now = OSAtomicAdd32Barrier(1, activePullsPtr)
        while true {
            let curMax = OSAtomicAdd32Barrier(0, maxActivePullsPtr)
            if now <= curMax { break }
            if OSAtomicCompareAndSwap32Barrier(curMax, now, maxActivePullsPtr) { break }
        }
    }

    @inline(__always)
    func exitPullInvocation() {
        _ = OSAtomicAdd32Barrier(-1, activePullsPtr)
    }

    func snapshot() -> OutputResourceCounters {
        let activePulls = Int(max(0, OSAtomicAdd32Barrier(0, activePullsPtr)))
        let maxPulls = Int(max(0, OSAtomicAdd32Barrier(0, maxActivePullsPtr)))
        return controlLock.withLock { s in
            OutputResourceCounters(
                installedPulls: s.installedPulls,
                maxInstalledPulls: s.maxInstalledPulls,
                runningOutputUnits: s.runningOutputUnits,
                maxRunningOutputUnits: s.maxRunningOutputUnits,
                runningCoreAudioUnits: s.runningCoreAudioUnits,
                maxRunningCoreAudioUnits: s.maxRunningCoreAudioUnits,
                activePullInvocations: activePulls,
                maxActivePullInvocations: maxPulls
            )
        }
    }

    func resetHighWaterMarks() {
        let activePulls = OSAtomicAdd32Barrier(0, activePullsPtr)
        while true {
            let cur = OSAtomicAdd32Barrier(0, maxActivePullsPtr)
            if OSAtomicCompareAndSwap32Barrier(cur, activePulls, maxActivePullsPtr) { break }
        }
        controlLock.withLock { s in
            s.maxInstalledPulls = s.installedPulls
            s.maxRunningOutputUnits = s.runningOutputUnits
            s.maxRunningCoreAudioUnits = s.runningCoreAudioUnits
        }
    }
}

internal final class TrackedOutputUnitHandle: OutputUnitHandle, @unchecked Sendable {
    private struct State {
        var started: Bool = false
        var disposed: Bool = false
    }

    private let inner: any OutputUnitHandle
    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())

    init(_ inner: any OutputUnitHandle) {
        self.inner = inner
    }

    deinit {
        stopAndDispose()
    }

    var deviceID: AudioObjectID { inner.deviceID }
    var deviceUID: String { inner.deviceUID }
    var deviceSampleRate: Double { inner.deviceSampleRate }
    var deviceBufferFrames: UInt32 { inner.deviceBufferFrames }
    var timing: StreamTiming { inner.timing }

    func readBoundDeviceID() -> AudioObjectID {
        inner.readBoundDeviceID()
    }

    func start(beforeHardwareStart: @Sendable () -> Bool) throws {
        try inner.start(beforeHardwareStart: beforeHardwareStart)
        let didMarkStarted = stateLock.withLock { s -> Bool in
            guard !s.started, !s.disposed else { return false }
            s.started = true
            return true
        }
        if didMarkStarted {
            OutputResourceAccounting.shared.outputUnitDidStart()
        }
    }

    func stopAndDispose() {
        let (shouldDispose, wasStarted) = stateLock.withLock { s -> (Bool, Bool) in
            guard !s.disposed else { return (false, false) }
            s.disposed = true
            let started = s.started
            s.started = false
            return (true, started)
        }
        guard shouldDispose else { return }
        inner.stopAndDispose()
        if wasStarted {
            OutputResourceAccounting.shared.outputUnitDidStop()
        }
    }
}

public extension BlackHoleOutput {
    /// DEBUG-only independent process-wide atomic resource counters.
    static func resourceCounters() -> OutputResourceCounters {
        OutputResourceAccounting.shared.snapshot()
    }

    /// DEBUG-only reset of process-wide high-water marks back to live counts.
    static func resetResourceHighWaterMarks() {
        OutputResourceAccounting.shared.resetHighWaterMarks()
    }
}
#endif
