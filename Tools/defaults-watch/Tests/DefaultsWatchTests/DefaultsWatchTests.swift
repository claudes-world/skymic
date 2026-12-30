// SPDX-License-Identifier: MIT

import CoreAudio
import DefaultsWatchCore
import Foundation
import os
import XCTest

private final class FakeDefaultsWatchHAL: DefaultsWatchHAL, @unchecked Sendable {
    private struct ListenerEntry: @unchecked Sendable {
        let queue: DispatchQueue
        let handler: @Sendable () -> Void
    }

    private struct State: @unchecked Sendable {
        var snapshot: DefaultsSnapshot
        var listeners: [DefaultsWatchListenerKind: ListenerEntry] = [:]
        var addAttempts: [DefaultsWatchListenerKind: Int] = [:]
        var failureRule: (@Sendable (DefaultsWatchListenerKind, Int) -> OSStatus)? = nil
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(snapshot: DefaultsSnapshot) {
        self.lock = OSAllocatedUnfairLock(initialState: State(snapshot: snapshot))
    }

    func setSnapshot(_ snapshot: DefaultsSnapshot) {
        lock.withLock { $0.snapshot = snapshot }
    }

    func setFailureRule(_ rule: (@Sendable (DefaultsWatchListenerKind, Int) -> OSStatus)?) {
        lock.withLock { $0.failureRule = rule }
    }

    var registeredKinds: Set<DefaultsWatchListenerKind> {
        lock.withLock { Set($0.listeners.keys) }
    }

    func emit(_ kind: DefaultsWatchListenerKind) {
        let entry = lock.withLock { $0.listeners[kind] }
        guard let entry else { return }
        entry.queue.sync {
            entry.handler()
        }
    }

    // MARK: - DefaultsWatchHAL

    func readSnapshot() -> DefaultsSnapshot {
        lock.withLock { $0.snapshot }
    }

    func readDeviceInfo(for kind: DefaultDeviceKind) -> AudioDeviceInfo {
        let snap = lock.withLock { $0.snapshot }
        switch kind {
        case .input: return snap.input
        case .output: return snap.output
        case .systemOutput: return snap.systemOutput
        }
    }

    func addListener(
        kind: DefaultsWatchListenerKind,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> OSStatus {
        lock.withLock { state in
            let attempt = (state.addAttempts[kind] ?? 0) + 1
            state.addAttempts[kind] = attempt
            if let rule = state.failureRule {
                let status = rule(kind, attempt)
                if status != noErr {
                    return status
                }
            }
            state.listeners[kind] = ListenerEntry(queue: queue, handler: handler)
            return noErr
        }
    }

    func removeAllListeners() {
        lock.withLock { $0.listeners.removeAll() }
    }
}

final class DefaultsWatchTests: XCTestCase {
    private let devA = AudioDeviceInfo(id: 73, uid: "AVIODevice", name: "Apple Virtual Sound Device")
    private let devIn = AudioDeviceInfo(id: 79, uid: "AVIODevice 2", name: "Apple Virtual Sound Device")
    private let devBH = AudioDeviceInfo(id: 88, uid: "BlackHole2ch_UID", name: "BlackHole 2ch")

    func testNoChangesExitsZero() {
        let initial = DefaultsSnapshot(input: devIn, output: devA, systemOutput: devA)
        var tracker = DefaultsChangeTracker(initial: initial)

        XCTAssertNil(tracker.observe(kind: .output, updated: devA, timestamp: "t1"))
        XCTAssertEqual(tracker.changeCount, 0)
        XCTAssertEqual(tracker.exitCode(finalSnapshot: initial), 0)
    }

    func testPersistentChangeExitsOne() {
        let initial = DefaultsSnapshot(input: devIn, output: devA, systemOutput: devA)
        var tracker = DefaultsChangeTracker(initial: initial)

        let rec = tracker.observe(kind: .output, updated: devBH, timestamp: "t1")
        XCTAssertEqual(rec?.previous, devA)
        XCTAssertEqual(rec?.current, devBH)
        XCTAssertEqual(tracker.changeCount, 1)

        let finalSnap = DefaultsSnapshot(input: devIn, output: devBH, systemOutput: devA)
        XCTAssertEqual(tracker.exitCode(finalSnapshot: finalSnap), 1)
    }

    func testTransientChangeAndRestoreStillExitsOne() {
        let initial = DefaultsSnapshot(input: devIn, output: devA, systemOutput: devA)
        var tracker = DefaultsChangeTracker(initial: initial)

        let r1 = tracker.observe(kind: .output, updated: devBH, timestamp: "t1")
        let r2 = tracker.observe(kind: .output, updated: devA, timestamp: "t2")
        XCTAssertNotNil(r1)
        XCTAssertNotNil(r2)
        XCTAssertEqual(tracker.changeCount, 2)
        XCTAssertEqual(tracker.exitCode(finalSnapshot: initial), 1)
    }

    func testInputAndSystemOutputChangesDetected() {
        let initial = DefaultsSnapshot(input: devIn, output: devA, systemOutput: devA)
        var tracker = DefaultsChangeTracker(initial: initial)

        let changed = DefaultsSnapshot(input: devBH, output: devA, systemOutput: devBH)
        let records = tracker.reconcile(snapshot: changed, timestamp: "t1", reason: "coreaudiod_restarted")
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(Set(records.map(\.kind)), [.input, .systemOutput])
        XCTAssertEqual(tracker.exitCode(finalSnapshot: changed), 1)
    }

    // MARK: - Failed required registrations (initial and post-restart) must return exit code 2

    func testStartupFailureToRegisterServiceRestartListenerFailsAndExitsTwo() {
        let initial = DefaultsSnapshot(input: devIn, output: devA, systemOutput: devA)
        let hal = FakeDefaultsWatchHAL(snapshot: initial)
        hal.setFailureRule { kind, _ in
            kind == .serviceRestarted ? OSStatus(kAudioHardwareUnspecifiedError) : noErr
        }

        let session = DefaultsWatchSession(hal: hal, logOut: { _ in }, logErr: { _ in })
        XCTAssertFalse(session.start(), "Startup must fail when service-restarted listener cannot be registered")
        XCTAssertTrue(hal.registeredKinds.isEmpty, "Partial listeners must be rolled back on startup failure")
        XCTAssertFalse(session.monitoringFailures.isEmpty)
        XCTAssertEqual(session.finish(reason: "test"), 2)
    }

    func testPostRestartDefaultListenerReinstallFailureReturnsExitTwoEvenWhenFinalSnapshotMatches() {
        let initial = DefaultsSnapshot(input: devIn, output: devA, systemOutput: devA)
        let hal = FakeDefaultsWatchHAL(snapshot: initial)
        hal.setFailureRule { kind, attempt in
            // Startup (attempt 1) succeeds for all 4 listeners; post-restart reinstall (attempt 2) fails on default_output.
            if kind == .defaultDevice(.output) && attempt == 2 {
                return OSStatus(kAudioHardwareUnspecifiedError)
            }
            return noErr
        }

        let session = DefaultsWatchSession(hal: hal, logOut: { _ in }, logErr: { _ in })
        XCTAssertTrue(session.start())
        XCTAssertEqual(hal.registeredKinds, Set(DefaultsWatchListenerKind.allRequired))

        // Service restarts; default_output listener fails to reinstall.
        hal.emit(.serviceRestarted)
        XCTAssertTrue(hal.registeredKinds.isEmpty, "Partial listeners after failed reinstall must roll back")
        XCTAssertFalse(session.monitoringFailures.isEmpty)

        // Simulate a transient default change during the monitoring gap that restores to initial snapshot.
        hal.setSnapshot(DefaultsSnapshot(input: devIn, output: devBH, systemOutput: devA))
        hal.setSnapshot(initial)

        // Final snapshot equals initial, yet verification MUST fail with exit code 2 (never 0!).
        XCTAssertEqual(session.finish(reason: "SIGTERM"), 2)
    }

    func testPostRestartServiceRestartListenerReinstallFailureReturnsExitTwo() {
        let initial = DefaultsSnapshot(input: devIn, output: devA, systemOutput: devA)
        let hal = FakeDefaultsWatchHAL(snapshot: initial)
        hal.setFailureRule { kind, attempt in
            if kind == .serviceRestarted && attempt == 2 {
                return OSStatus(kAudioHardwareUnspecifiedError)
            }
            return noErr
        }

        let session = DefaultsWatchSession(hal: hal, logOut: { _ in }, logErr: { _ in })
        XCTAssertTrue(session.start())

        hal.emit(.serviceRestarted)
        XCTAssertFalse(session.monitoringFailures.isEmpty)
        XCTAssertEqual(session.finish(reason: "SIGTERM"), 2)
    }

    func testHealthyServiceRestartReinstallsAllRequiredListenersAndExitsZeroWhenUnchanged() {
        let initial = DefaultsSnapshot(input: devIn, output: devA, systemOutput: devA)
        let hal = FakeDefaultsWatchHAL(snapshot: initial)

        let session = DefaultsWatchSession(hal: hal, logOut: { _ in }, logErr: { _ in })
        XCTAssertTrue(session.start())
        XCTAssertEqual(hal.registeredKinds, Set(DefaultsWatchListenerKind.allRequired))

        hal.emit(.serviceRestarted)
        XCTAssertEqual(hal.registeredKinds, Set(DefaultsWatchListenerKind.allRequired))
        XCTAssertTrue(session.monitoringFailures.isEmpty)
        XCTAssertEqual(session.finish(reason: "SIGTERM"), 0)
    }
}
