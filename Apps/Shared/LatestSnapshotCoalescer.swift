// SPDX-License-Identifier: MIT

import Foundation
import os

/// Keeps only the latest generation-numbered immutable snapshot for MainActor UI delivery
/// without ever blocking the producing runner queue.
public final class LatestSnapshotCoalescer<Snapshot: Sendable>: @unchecked Sendable {
    private struct State {
        var latestGeneration: UInt64 = 0
        var pendingSnapshot: Snapshot?
        var drainScheduled: Bool = false
        var stopped: Bool = false
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let deliver: @MainActor @Sendable (Snapshot) -> Void

    public init(deliver: @escaping @MainActor @Sendable (Snapshot) -> Void) {
        self.deliver = deliver
    }

    public func publish(generation: UInt64, snapshot: Snapshot) {
        let shouldSchedule = lock.withLock { s -> Bool in
            guard !s.stopped else { return false }
            guard generation >= s.latestGeneration else { return false }
            s.latestGeneration = generation
            s.pendingSnapshot = snapshot
            if s.drainScheduled {
                return false
            }
            s.drainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        Task { @MainActor [weak self] in
            self?.drainOnMainActor()
        }
    }

    public func stop() {
        lock.withLock { s in
            s.stopped = true
            s.pendingSnapshot = nil
            s.drainScheduled = false
        }
    }

    @MainActor
    private func drainOnMainActor() {
        while true {
            let next: Snapshot? = lock.withLock { s in
                guard !s.stopped, let snap = s.pendingSnapshot else {
                    s.drainScheduled = false
                    return nil
                }
                s.pendingSnapshot = nil
                return snap
            }
            guard let next else { return }
            deliver(next)
        }
    }
}
