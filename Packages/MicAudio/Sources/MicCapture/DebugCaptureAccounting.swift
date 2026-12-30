// SPDX-License-Identifier: MIT

#if DEBUG
import Foundation
import os

/// DEBUG-only independent process-wide atomic counters for started capture units
/// (both real AudioUnits and Debug Simulator tone/chirp runners).
/// Compiled out completely in Release builds.
public struct CaptureResourceCounters: Equatable, Sendable {
    public let runningCaptureUnits: Int
    public let maxRunningCaptureUnits: Int
}

internal final class CaptureResourceAccounting: @unchecked Sendable {
    static let shared = CaptureResourceAccounting()

    private struct State {
        var runningCaptureUnits: Int = 0
        var maxRunningCaptureUnits: Int = 0
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    func unitDidStart() {
        lock.withLock { s in
            s.runningCaptureUnits += 1
            if s.runningCaptureUnits > s.maxRunningCaptureUnits {
                s.maxRunningCaptureUnits = s.runningCaptureUnits
            }
        }
    }

    func unitDidStop() {
        lock.withLock { s in
            s.runningCaptureUnits = max(0, s.runningCaptureUnits - 1)
        }
    }

    func snapshot() -> CaptureResourceCounters {
        lock.withLock { s in
            CaptureResourceCounters(
                runningCaptureUnits: s.runningCaptureUnits,
                maxRunningCaptureUnits: s.maxRunningCaptureUnits
            )
        }
    }

    func resetHighWaterMarks() {
        lock.withLock { s in
            s.maxRunningCaptureUnits = s.runningCaptureUnits
        }
    }
}

public extension MicrophoneCapture {
    /// DEBUG-only independent process-wide atomic capture-unit counters.
    static func resourceCounters() -> CaptureResourceCounters {
        CaptureResourceAccounting.shared.snapshot()
    }

    /// DEBUG-only reset of process-wide capture-unit high-water marks back to live count.
    static func resetResourceHighWaterMarks() {
        CaptureResourceAccounting.shared.resetHighWaterMarks()
    }
}
#endif
