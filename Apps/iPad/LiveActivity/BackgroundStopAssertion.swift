// SPDX-License-Identifier: MIT
import Foundation
import os
import UIKit

/// Protocol for acquiring a bounded iOS background execution assertion (`UIApplication.beginBackgroundTask`)
/// so Live Activity teardown survives the window immediately after audio capture stops in the background.
public protocol BackgroundExecutionAsserting: AnyObject, Sendable {
    /// Synchronously begins a bounded background execution task and returns an idempotent release closure.
    /// `onExpiration` is invoked if the OS expires the task before the release closure is called.
    func beginTask(
        named name: String,
        onExpiration: @escaping @Sendable () -> Void
    ) -> (@Sendable () -> Void)
}

/// Low-level seam over `UIApplication.beginBackgroundTask` / `endBackgroundTask` enabling
/// deterministic unit testing of synchronous expiration during startup.
public protocol SystemBackgroundTaskAPI: Sendable {
    func beginBackgroundTask(
        withName taskName: String?,
        expirationHandler handler: (@Sendable () -> Void)?
    ) -> UIBackgroundTaskIdentifier

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier)
}

/// Production `SystemBackgroundTaskAPI` backed by `UIApplication`.
public struct UIKitSystemBackgroundTaskAPI: SystemBackgroundTaskAPI, @unchecked Sendable {
    private let application: UIApplication

    @MainActor
    public init(application: UIApplication = .shared) {
        self.application = application
    }

    public func beginBackgroundTask(
        withName taskName: String?,
        expirationHandler handler: (@Sendable () -> Void)?
    ) -> UIBackgroundTaskIdentifier {
        application.beginBackgroundTask(withName: taskName) {
            handler?()
        }
    }

    public func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        application.endBackgroundTask(identifier)
    }
}

/// Production `BackgroundExecutionAsserting` backed by `UIApplication.beginBackgroundTask`
/// with an explicit lock-protected `.starting -> .active(id) -> .finished` state machine.
///
/// If the OS invokes the expiration handler synchronously before `beginBackgroundTask` returns its
/// task identifier, the state transitions `.starting -> .finished` and the newly returned identifier
/// is ended immediately upon return.
public final class UIKitBackgroundExecutionAsserter: BackgroundExecutionAsserting, @unchecked Sendable {
    public enum TaskState: Equatable, Sendable {
        case starting
        case active(UIBackgroundTaskIdentifier)
        case finished
    }

    private let api: any SystemBackgroundTaskAPI

    @MainActor
    public convenience init(application: UIApplication = .shared) {
        self.init(api: UIKitSystemBackgroundTaskAPI(application: application))
    }

    public init(api: any SystemBackgroundTaskAPI) {
        self.api = api
    }

    public func beginTask(
        named name: String,
        onExpiration: @escaping @Sendable () -> Void
    ) -> (@Sendable () -> Void) {
        let stateLock = OSAllocatedUnfairLock<TaskState>(initialState: .starting)
        let api = self.api

        let endOnce: @Sendable () -> Void = {
            let idToEnd: UIBackgroundTaskIdentifier? = stateLock.withLock { state in
                switch state {
                case .starting:
                    state = .finished
                    return nil
                case .active(let id):
                    state = .finished
                    return id
                case .finished:
                    return nil
                }
            }
            if let idToEnd, idToEnd != .invalid {
                api.endBackgroundTask(idToEnd)
            }
        }

        let startedID = api.beginBackgroundTask(withName: name) {
            let (shouldNotify, idToEnd): (Bool, UIBackgroundTaskIdentifier?) = stateLock.withLock { state in
                switch state {
                case .starting:
                    state = .finished
                    return (true, nil)
                case .active(let id):
                    state = .finished
                    return (true, id)
                case .finished:
                    return (false, nil)
                }
            }
            if shouldNotify {
                onExpiration()
            }
            if let idToEnd, idToEnd != .invalid {
                api.endBackgroundTask(idToEnd)
            }
        }

        let idToEndImmediately: UIBackgroundTaskIdentifier? = stateLock.withLock { state in
            switch state {
            case .starting:
                if startedID == .invalid {
                    state = .finished
                } else {
                    state = .active(startedID)
                }
                return nil
            case .finished:
                // Expired or released synchronously during startup: end the returned ID immediately.
                return (startedID != .invalid) ? startedID : nil
            case .active:
                return (startedID != .invalid) ? startedID : nil
            }
        }
        if let idToEndImmediately {
            api.endBackgroundTask(idToEndImmediately)
        }

        return endOnce
    }
}

/// Coordinates handoff of epoch-associated bounded background execution assertions between
/// `SenderEffectRunner` (which acquires an assertion strictly before `capture.stop()` releases the
/// audio background mode) and `LiveActivityManager` (which retains that assertion until
/// `driver.endActivity(...)` completes, replacement teardown finishes, or the OS expires the task).
public final class BackgroundStopAssertionCoordinator: @unchecked Sendable {
    private struct Entry {
        let epoch: UInt64
        let release: @Sendable () -> Void
    }

    private struct State {
        var unclaimed: [Entry] = []
    }

    private let asserter: any BackgroundExecutionAsserting
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    public init(asserter: any BackgroundExecutionAsserting) {
        self.asserter = asserter
    }

    /// Number of currently unclaimed pre-acquired assertions (for deterministic verification).
    public var unclaimedCount: Int {
        lock.withLock { $0.unclaimed.count }
    }

    /// Acquires a bounded background execution assertion synchronously before audio capture stops,
    /// tagged with the stopping capture `epoch`.
    public func acquireBeforeCaptureStop(epoch: UInt64) {
        let release = asserter.beginTask(named: "SkyMic.LiveActivityStop.\(epoch)") {}
        lock.withLock { state in
            state.unclaimed.append(Entry(epoch: epoch, release: release))
        }
    }

    /// Claims all assertions acquired for capture epochs OTHER than `currentEpoch` (e.g. a prior
    /// stopped epoch during a coalesced Stop/Start replacement), returning `nil` if none exist.
    public func claimAssertions(excludingEpoch currentEpoch: UInt64) -> (@Sendable () -> Void)? {
        let claimed: [@Sendable () -> Void] = lock.withLock { state in
            var matched: [@Sendable () -> Void] = []
            var remaining: [Entry] = []
            for entry in state.unclaimed {
                if entry.epoch != currentEpoch {
                    matched.append(entry.release)
                } else {
                    remaining.append(entry)
                }
            }
            state.unclaimed = remaining
            return matched
        }
        guard !claimed.isEmpty else { return nil }
        return Self.combineIdempotent(claimed)
    }

    /// Claims any assertions previously acquired before `capture.stop()`, without starting a new one.
    /// Returns `nil` when no unclaimed assertions exist.
    public func drainAcquiredAssertions() -> (@Sendable () -> Void)? {
        let claimed = lock.withLock { state -> [@Sendable () -> Void] in
            let list = state.unclaimed.map(\.release)
            state.unclaimed.removeAll()
            return list
        }
        guard !claimed.isEmpty else { return nil }
        return Self.combineIdempotent(claimed)
    }

    /// Claims any pre-acquired assertions or, if none were pre-acquired, acquires a fresh bounded
    /// assertion to protect an in-flight `driver.endActivity(...)` call.
    public func claimOrAcquireForActivityEnd() -> (@Sendable () -> Void) {
        if let claimed = drainAcquiredAssertions() {
            return claimed
        }
        let fresh = asserter.beginTask(named: "SkyMic.LiveActivityEnd") {}
        return Self.combineIdempotent([fresh])
    }

    /// Releases any unclaimed assertions immediately (e.g., on teardown).
    public func releaseAll() {
        drainAcquiredAssertions()?()
    }

    /// Combines multiple optional release closures into a single idempotent release closure.
    public static func combineOptional(_ releases: [(@Sendable () -> Void)?]) -> (@Sendable () -> Void)? {
        let nonNil = releases.compactMap { $0 }
        guard !nonNil.isEmpty else { return nil }
        return combineIdempotent(nonNil)
    }

    private static func combineIdempotent(_ releases: [@Sendable () -> Void]) -> (@Sendable () -> Void) {
        let done = OSAllocatedUnfairLock<Bool>(initialState: false)
        return {
            let shouldRun = done.withLock { finished -> Bool in
                if finished { return false }
                finished = true
                return true
            }
            guard shouldRun else { return }
            for release in releases {
                release()
            }
        }
    }
}
