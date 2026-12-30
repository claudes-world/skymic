// SPDX-License-Identifier: MIT

import AudioToolbox
import CMicOutputRT
import CoreAudio
import Foundation
import MicLinkCore
import os
import XCTest

@testable import MicOutput

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }

    mutating func nextBool(percentTrue: Int = 50) -> Bool {
        nextInt(upperBound: 100) < percentTrue
    }
}

/// Gate that supports both opportunistic blocking and acknowledged-entry measured holds
/// for `openUnit` or `unit.start()`.
private final class BlockGate: @unchecked Sendable {
    private struct State {
        var armed = false
        var entrySignal: DispatchSemaphore? = nil
        var waiters: [(sem: DispatchSemaphore, enteredNs: UInt64)] = []
        var blockCount = 0
        var maxMeasuredHoldMs: Double = 0
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func armOpportunistic() {
        lock.withLock { state in
            state.armed = true
            state.entrySignal = nil
        }
    }

    /// Arms a one-shot block and returns a semaphore that is signaled only when a worker
    /// actually enters `waitIfArmed()`.
    func armWithEntryAck() -> DispatchSemaphore {
        let entry = DispatchSemaphore(value: 0)
        lock.withLock { state in
            state.armed = true
            state.entrySignal = entry
        }
        return entry
    }

    func waitIfArmed() {
        let waitInfo: (sem: DispatchSemaphore, enteredNs: UInt64, entrySignal: DispatchSemaphore?)? =
            lock.withLock { state in
                guard state.armed else { return nil }
                state.armed = false
                state.blockCount += 1
                let now = DispatchTime.now().uptimeNanoseconds
                let s = DispatchSemaphore(value: 0)
                let ack = state.entrySignal
                state.entrySignal = nil
                state.waiters.append((s, now))
                return (s, now, ack)
            }

        guard let info = waitInfo else { return }
        info.entrySignal?.signal()
        info.sem.wait()
        let exitNs = DispatchTime.now().uptimeNanoseconds
        if exitNs > info.enteredNs {
            let heldMs = Double(exitNs - info.enteredNs) / 1_000_000.0
            lock.withLock { state in
                if heldMs > state.maxMeasuredHoldMs {
                    state.maxMeasuredHoldMs = heldMs
                }
            }
        }
    }

    /// Releases all currently blocked waiters and returns the maximum wall-clock duration (ms)
    /// that any released waiter was actually held inside the gate.
    @discardableResult
    func releaseAll() -> Double {
        let releaseNs = DispatchTime.now().uptimeNanoseconds
        let waiters: [(sem: DispatchSemaphore, enteredNs: UInt64)] = lock.withLock { state in
            state.armed = false
            state.entrySignal = nil
            let existing = state.waiters
            state.waiters.removeAll()
            return existing
        }
        var maxHeldMs = 0.0
        for item in waiters {
            if releaseNs > item.enteredNs {
                let heldMs = Double(releaseNs - item.enteredNs) / 1_000_000.0
                if heldMs > maxHeldMs {
                    maxHeldMs = heldMs
                }
            }
            item.sem.signal()
        }
        return maxHeldMs
    }

    var blockCount: Int { lock.withLock { $0.blockCount } }
    var maxMeasuredHoldMs: Double { lock.withLock { $0.maxMeasuredHoldMs } }
}

/// Continuously monitors inter-pull gaps from attachment strictly through detach or owner release.
/// There is NO way to stop monitoring without finalizing the tail gap up to detach/release.
private final class PullContinuityMonitor: @unchecked Sendable {
    private struct State {
        var active = false
        var finalized = false
        var attachedNs: UInt64 = 0
        var lastPullNs: UInt64 = 0
        var maxGapMs: Double = 0
        var pullCount: UInt64 = 0
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func markAttached() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { state in
            state.active = true
            state.finalized = false
            state.attachedNs = now
            state.lastPullNs = now
        }
    }

    func recordPull() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { state in
            guard state.active else { return }
            if state.lastPullNs != 0 && now > state.lastPullNs {
                let gapMs = Double(now - state.lastPullNs) / 1_000_000.0
                if gapMs > state.maxGapMs {
                    state.maxGapMs = gapMs
                }
            }
            state.lastPullNs = now
            state.pullCount &+= 1
        }
    }

    /// Finalizes the tail gap from the last pull up to the exact detach or owner-release instant.
    /// Idempotent so calling it at the release boundary freezes the exact release-boundary gap.
    @discardableResult
    func markDetachedAndFinalize() -> (maxGapMs: Double, pullCount: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        return lock.withLock { state in
            if state.active && !state.finalized {
                if state.lastPullNs != 0 && now > state.lastPullNs {
                    let tailGapMs = Double(now - state.lastPullNs) / 1_000_000.0
                    if tailGapMs > state.maxGapMs {
                        state.maxGapMs = tailGapMs
                    }
                }
                state.active = false
                state.finalized = true
            }
            return (state.maxGapMs, state.pullCount)
        }
    }
}

/// Independent audit log recording commands, backend world mutations, per-attempt backend queries,
/// worker serialization, ordered published notifications, and the exact owner-release boundary.
/// Completely independent of `BlackHoleOutput`'s state reports (a report can never justify itself).
private final class IndependentAuditLog: @unchecked Sendable {
    struct CommandRecord: Sendable {
        let token: UInt64
        let wanted: Bool
        let issuedAtNs: UInt64
        var completedIssueNs: UInt64?
        let deviceValidAtIssue: Bool
    }

    enum WorldEventKind: Sendable {
        case deviceAbsent(killedID: AudioObjectID?)
        case devicePresent(deviceID: AudioObjectID, rate: Double, buffer: UInt32)
        case deviceReplaced(killedID: AudioObjectID?, newID: AudioObjectID, rate: Double, buffer: UInt32)
        case rateOrBufferChanged(deviceID: AudioObjectID, rate: Double, buffer: UInt32)
        case serviceRestarted(killedID: AudioObjectID?, replacementID: AudioObjectID?, rate: Double?, buffer: UInt32?)
    }

    struct DeviceLifetime: Sendable {
        let lifetimeID: UInt64
        let deviceID: AudioObjectID
        let appearedStartNs: UInt64
        let appearedEndNs: UInt64
        var diedStartNs: UInt64? = nil
        var diedEndNs: UInt64? = nil
    }

    struct WorldEvent: Sendable {
        let startNs: UInt64
        let endNs: UInt64
        let beforeDeviceID: AudioObjectID?
        let afterDeviceID: AudioObjectID?
        let beforeLifetimeID: UInt64?
        let afterLifetimeID: UInt64?
        let kind: WorldEventKind
    }

    enum ObservationSource: Equatable, Sendable {
        case workerAttempt(UInt64)
        case controlQueue
    }

    enum BackendObservationKind: Sendable {
        case findDevice(AudioDeviceDescriptor?)
        case isDeviceAlive(deviceID: AudioObjectID, alive: Bool)
        case systemListenersReinstalledAfterRestart
    }

    struct BackendObservation: Sendable {
        let ns: UInt64
        let source: ObservationSource
        let kind: BackendObservationKind
    }

    struct AttemptRecord: Sendable {
        let attemptID: UInt64
        let beginNs: UInt64
        var endNs: UInt64?
        /// Strictly observations issued by THIS ONE worker attempt on `openQueue`.
        var observations: [BackendObservation] = []
    }

    struct AcceptedCommand: Equatable, Sendable {
        let token: UInt64
        let wanted: Bool
    }

    struct BoundarySnapshotRecord: Sendable {
        let snapshot: BlackHoleOutput.TestingStateSnapshot
        let latestAcceptedAtSnapshot: AcceptedCommand?
        let commandInFlightAtSnapshot: Bool
    }

    private struct State: Sendable {
        var nextToken: UInt64 = 0
        var lastToken: UInt64 = 0
        var lastWanted: Bool = false
        var released: Bool = false

        var commandsInOrder: [CommandRecord] = []
        var commandByToken: [UInt64: CommandRecord] = [:]
        var inFlightCommandCalls: Int = 0
        var maxCompletedSentToken: UInt64? = nil

        var acceptedCommands: [AcceptedCommand] = []
        var acceptedByToken: [UInt64: Bool] = [:]
        var latestAccepted: AcceptedCommand? = nil
        var acceptanceViolations: [String] = []

        var worldEvents: [WorldEvent] = []
        var nextLifetimeID: UInt64 = 1
        var currentWorldDeviceID: AudioObjectID? = nil
        var currentWorldLifetimeID: UInt64? = nil
        var deviceLifetimes: [DeviceLifetime] = []
        var controlObservations: [BackendObservation] = []
        var allObservations: [BackendObservation] = []
        var pendingDeliveredServiceRestarts: Int = 0

        var attempts: [UInt64: AttemptRecord] = [:]
        var activeWorkerCount: Int = 0
        var maxConcurrentWorkers: Int = 0

        var notifications: [BlackHoleOutput.TestingPublishedNotification] = []
        var observations: [StateObservation] = []
        var releaseBoundary: BoundarySnapshotRecord? = nil
        var deinitBoundary: BoundarySnapshotRecord? = nil
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func recordInitialDeviceState(valid: Bool, descriptor: AudioDeviceDescriptor?) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { st in
            if valid, let desc = descriptor {
                let lid = st.nextLifetimeID
                st.nextLifetimeID &+= 1
                st.currentWorldDeviceID = desc.deviceID
                st.currentWorldLifetimeID = lid
                st.deviceLifetimes.append(
                    DeviceLifetime(
                        lifetimeID: lid,
                        deviceID: desc.deviceID,
                        appearedStartNs: now,
                        appearedEndNs: now
                    )
                )
                st.worldEvents.append(
                    WorldEvent(
                        startNs: now,
                        endNs: now,
                        beforeDeviceID: nil,
                        afterDeviceID: desc.deviceID,
                        beforeLifetimeID: nil,
                        afterLifetimeID: lid,
                        kind: .devicePresent(
                            deviceID: desc.deviceID,
                            rate: desc.sampleRate,
                            buffer: desc.bufferFrameSize
                        )
                    )
                )
            } else {
                st.currentWorldDeviceID = nil
                st.currentWorldLifetimeID = nil
                st.worldEvents.append(
                    WorldEvent(
                        startNs: now,
                        endNs: now,
                        beforeDeviceID: nil,
                        afterDeviceID: nil,
                        beforeLifetimeID: nil,
                        afterLifetimeID: nil,
                        kind: .deviceAbsent(killedID: descriptor?.deviceID)
                    )
                )
            }
        }
    }

    func allocateAndBeginCommand(wanted: Bool, deviceValidNow: Bool) -> UInt64? {
        let now = DispatchTime.now().uptimeNanoseconds
        return lock.withLock { st in
            guard !st.released else { return nil }
            st.nextToken &+= 1
            let token = st.nextToken
            st.lastToken = token
            st.lastWanted = wanted
            st.inFlightCommandCalls += 1
            let rec = CommandRecord(
                token: token,
                wanted: wanted,
                issuedAtNs: now,
                completedIssueNs: nil,
                deviceValidAtIssue: deviceValidNow
            )
            st.commandsInOrder.append(rec)
            st.commandByToken[token] = rec
            return token
        }
    }

    func finishCommand(token: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { st in
            st.inFlightCommandCalls = max(0, st.inFlightCommandCalls - 1)
            if var rec = st.commandByToken[token] {
                rec.completedIssueNs = now
                st.commandByToken[token] = rec
                if let idx = st.commandsInOrder.lastIndex(where: { $0.token == token }) {
                    st.commandsInOrder[idx] = rec
                }
            }
            if st.maxCompletedSentToken == nil || token > st.maxCompletedSentToken! {
                st.maxCompletedSentToken = token
            }
        }
    }

    func allocateAndBeginConcurrentRace(
        firstWanted: Bool,
        secondWanted: Bool,
        deviceValidNow: Bool
    ) -> (UInt64, UInt64)? {
        let now = DispatchTime.now().uptimeNanoseconds
        return lock.withLock { st in
            guard !st.released else { return nil }
            let t1 = st.nextToken &+ 1
            let t2 = st.nextToken &+ 2
            st.nextToken = t2
            st.lastToken = t2
            st.lastWanted = secondWanted
            st.inFlightCommandCalls += 2

            let r1 = CommandRecord(
                token: t1,
                wanted: firstWanted,
                issuedAtNs: now,
                completedIssueNs: nil,
                deviceValidAtIssue: deviceValidNow
            )
            let r2 = CommandRecord(
                token: t2,
                wanted: secondWanted,
                issuedAtNs: now,
                completedIssueNs: nil,
                deviceValidAtIssue: deviceValidNow
            )
            st.commandsInOrder.append(r1)
            st.commandsInOrder.append(r2)
            st.commandByToken[t1] = r1
            st.commandByToken[t2] = r2
            return (t1, t2)
        }
    }

    func finishConcurrentRace(t1: UInt64, t2: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { st in
            st.inFlightCommandCalls = max(0, st.inFlightCommandCalls - 2)
            for tok in [t1, t2] {
                if var rec = st.commandByToken[tok] {
                    rec.completedIssueNs = now
                    st.commandByToken[tok] = rec
                    if let idx = st.commandsInOrder.lastIndex(where: { $0.token == tok }) {
                        st.commandsInOrder[idx] = rec
                    }
                }
            }
            if st.maxCompletedSentToken == nil || t2 > st.maxCompletedSentToken! {
                st.maxCompletedSentToken = t2
            }
        }
    }

    /// Called atomically under `BlackHoleOutput.machineLock` when a command is accepted.
    func recordCommandAccepted(token: UInt64, wanted: Bool) {
        lock.withLock { st in
            if let prev = st.latestAccepted, token <= prev.token {
                st.acceptanceViolations.append(
                    "Accepted non-increasing token \(token) (wanted=\(wanted)) after \(prev.token) (wanted=\(prev.wanted))"
                )
            }
            if let issued = st.commandByToken[token] {
                if issued.wanted != wanted {
                    st.acceptanceViolations.append(
                        "Accepted token \(token) with intent wanted=\(wanted), but caller issued wanted=\(issued.wanted)"
                    )
                }
            } else {
                st.acceptanceViolations.append(
                    "Accepted unknown/unissued token \(token) (wanted=\(wanted))"
                )
            }
            let accepted = AcceptedCommand(token: token, wanted: wanted)
            st.acceptedCommands.append(accepted)
            st.acceptedByToken[token] = wanted
            st.latestAccepted = accepted
            if !wanted {
                st.pendingDeliveredServiceRestarts = 0
            }
        }
    }

    func recordWorldEvent(
        startNs: UInt64,
        endNs: UInt64,
        kind: WorldEventKind,
        deliveredServiceRestart: Bool = false
    ) {
        lock.withLock { st in
            if deliveredServiceRestart {
                st.pendingDeliveredServiceRestarts += 1
            }
            let beforeID = st.currentWorldDeviceID
            let beforeLID = st.currentWorldLifetimeID

            func killCurrentLifetime() {
                guard let curLID = st.currentWorldLifetimeID,
                      let idx = st.deviceLifetimes.lastIndex(where: { $0.lifetimeID == curLID }),
                      st.deviceLifetimes[idx].diedEndNs == nil else {
                    return
                }
                st.deviceLifetimes[idx].diedStartNs = startNs
                st.deviceLifetimes[idx].diedEndNs = endNs
            }

            func createLifetime(deviceID: AudioObjectID) -> UInt64 {
                let lid = st.nextLifetimeID
                st.nextLifetimeID &+= 1
                st.deviceLifetimes.append(
                    DeviceLifetime(
                        lifetimeID: lid,
                        deviceID: deviceID,
                        appearedStartNs: startNs,
                        appearedEndNs: endNs
                    )
                )
                return lid
            }

            let afterID: AudioObjectID?
            let afterLID: UInt64?
            switch kind {
            case .deviceAbsent:
                afterID = nil
                afterLID = nil
                killCurrentLifetime()
            case .devicePresent(let deviceID, _, _):
                afterID = deviceID
                afterLID = createLifetime(deviceID: deviceID)
            case .deviceReplaced(_, let newID, _, _):
                killCurrentLifetime()
                afterID = newID
                afterLID = createLifetime(deviceID: newID)
            case .rateOrBufferChanged(let deviceID, _, _):
                afterID = deviceID
                afterLID = beforeLID
            case .serviceRestarted(_, let replacementID, _, _):
                killCurrentLifetime()
                afterID = replacementID
                if let replacementID {
                    afterLID = createLifetime(deviceID: replacementID)
                } else {
                    afterLID = nil
                }
            }
            st.currentWorldDeviceID = afterID
            st.currentWorldLifetimeID = afterLID
            st.worldEvents.append(
                WorldEvent(
                    startNs: startNs,
                    endNs: endNs,
                    beforeDeviceID: beforeID,
                    afterDeviceID: afterID,
                    beforeLifetimeID: beforeLID,
                    afterLifetimeID: afterLID,
                    kind: kind
                )
            )
        }
    }

    func recordWorkerBegin(attemptID: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { st in
            st.activeWorkerCount += 1
            if st.activeWorkerCount > st.maxConcurrentWorkers {
                st.maxConcurrentWorkers = st.activeWorkerCount
            }
            st.attempts[attemptID] = AttemptRecord(attemptID: attemptID, beginNs: now, endNs: nil)
        }
    }

    func recordWorkerEnd(attemptID: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { st in
            st.activeWorkerCount = max(0, st.activeWorkerCount - 1)
            if var rec = st.attempts[attemptID] {
                rec.endNs = now
                st.attempts[attemptID] = rec
            }
        }
    }

    func recordFindDeviceObservation(_ descriptor: AudioDeviceDescriptor?, workerAttemptID: UInt64?) {
        let now = DispatchTime.now().uptimeNanoseconds
        let source: ObservationSource = workerAttemptID.map { .workerAttempt($0) } ?? .controlQueue
        let obs = BackendObservation(ns: now, source: source, kind: .findDevice(descriptor))
        lock.withLock { st in
            st.allObservations.append(obs)
            if let attemptID = workerAttemptID {
                if var rec = st.attempts[attemptID] {
                    rec.observations.append(obs)
                    st.attempts[attemptID] = rec
                }
            } else {
                st.controlObservations.append(obs)
            }
        }
    }

    func recordIsDeviceAliveObservation(deviceID: AudioObjectID, alive: Bool, workerAttemptID: UInt64?) {
        let now = DispatchTime.now().uptimeNanoseconds
        let source: ObservationSource = workerAttemptID.map { .workerAttempt($0) } ?? .controlQueue
        let obs = BackendObservation(ns: now, source: source, kind: .isDeviceAlive(deviceID: deviceID, alive: alive))
        lock.withLock { st in
            st.allObservations.append(obs)
            if let attemptID = workerAttemptID {
                if var rec = st.attempts[attemptID] {
                    rec.observations.append(obs)
                    st.attempts[attemptID] = rec
                }
            } else {
                st.controlObservations.append(obs)
            }
        }
    }

    func recordSystemListenerInstall() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock { st in
            guard st.pendingDeliveredServiceRestarts > 0 else { return }
            st.pendingDeliveredServiceRestarts -= 1
            let obs = BackendObservation(
                ns: now,
                source: .controlQueue,
                kind: .systemListenersReinstalledAfterRestart
            )
            st.allObservations.append(obs)
            st.controlObservations.append(obs)
        }
    }

    func recordPublishedNotification(_ notification: BlackHoleOutput.TestingPublishedNotification) {
        lock.withLock { st in
            st.notifications.append(notification)
            if case .state(let token, let state, _) = notification {
                st.observations.append(StateObservation(token: token, state: state))
            }
        }
    }

    /// Called atomically under `BlackHoleOutput.machineLock` right as the owner drops its reference,
    /// including when another thread has a command in flight.
    func recordReleaseOwnerSnapshot(_ snapshot: BlackHoleOutput.TestingStateSnapshot) {
        lock.withLock { st in
            st.released = true
            st.releaseBoundary = BoundarySnapshotRecord(
                snapshot: snapshot,
                latestAcceptedAtSnapshot: st.latestAccepted,
                commandInFlightAtSnapshot: st.inFlightCommandCalls > 0
            )
        }
    }

    /// Called atomically under `BlackHoleOutput.machineLock` inside `BlackHoleOutput.deinit`
    /// at the exact instant teardown seals command acceptance (`isTornDown = true`).
    func recordDeinitSnapshot(_ snapshot: BlackHoleOutput.TestingStateSnapshot) {
        lock.withLock { st in
            st.deinitBoundary = BoundarySnapshotRecord(
                snapshot: snapshot,
                latestAcceptedAtSnapshot: st.latestAccepted,
                commandInFlightAtSnapshot: st.inFlightCommandCalls > 0
            )
        }
    }

    var isReleased: Bool { lock.withLock { $0.released } }
    var releaseHadCommandInFlight: Bool {
        lock.withLock { ($0.releaseBoundary?.commandInFlightAtSnapshot ?? false) || ($0.deinitBoundary?.commandInFlightAtSnapshot ?? false) }
    }
    var lastToken: UInt64 { lock.withLock { $0.lastToken } }
    var lastWanted: Bool { lock.withLock { $0.lastWanted } }
    var maxConcurrentWorkers: Int { lock.withLock { $0.maxConcurrentWorkers } }
    var observations: [StateObservation] { lock.withLock { $0.observations } }

    private func assertSnapshotMatchesExactLatestAccepted(
        seq: Int,
        label: String,
        record: BoundarySnapshotRecord,
        file: StaticString,
        line: UInt
    ) {
        let snap = record.snapshot
        guard let latest = record.latestAcceptedAtSnapshot else {
            XCTAssertEqual(
                snap.state,
                .stopped,
                "Seq \(seq) [\(label)]: expected .stopped before any command accepted, got \(snap.state)",
                file: file,
                line: line
            )
            XCTAssertNil(
                snap.notifiedToken,
                "Seq \(seq) [\(label)]: unexpected notifiedToken \(String(describing: snap.notifiedToken)) before any command accepted",
                file: file,
                line: line
            )
            return
        }

        if !latest.wanted {
            XCTAssertEqual(
                snap.state,
                .stopped,
                "Seq \(seq) [\(label)]: latest accepted stop (token \(latest.token), inFlight=\(record.commandInFlightAtSnapshot)) violated; state=\(snap.state)",
                file: file,
                line: line
            )
            XCTAssertEqual(
                snap.notifiedToken,
                latest.token,
                "Seq \(seq) [\(label)]: latest accepted stop token \(latest.token) did not match notifiedToken \(String(describing: snap.notifiedToken)) (inFlight=\(record.commandInFlightAtSnapshot))",
                file: file,
                line: line
            )
            XCTAssertEqual(
                snap.notifiedState,
                .stopped,
                "Seq \(seq) [\(label)]: notifiedState \(String(describing: snap.notifiedState)) did not match .stopped for stop token \(latest.token)",
                file: file,
                line: line
            )
            XCTAssertNil(
                snap.pendingRunningConfirmationToken,
                "Seq \(seq) [\(label)]: stop token \(latest.token) left pendingRunningConfirmationToken set",
                file: file,
                line: line
            )
        } else {
            XCTAssertNotEqual(
                snap.state,
                .stopped,
                "Seq \(seq) [\(label)]: latest accepted start (token \(latest.token), inFlight=\(record.commandInFlightAtSnapshot)) violated; state=.stopped",
                file: file,
                line: line
            )
            XCTAssertEqual(
                snap.phaseToken,
                latest.token,
                "Seq \(seq) [\(label)]: latest accepted start token \(latest.token) did not match phaseToken \(String(describing: snap.phaseToken)) (state=\(snap.state), inFlight=\(record.commandInFlightAtSnapshot))",
                file: file,
                line: line
            )
            if let deferredToken = snap.pendingRunningConfirmationToken {
                XCTAssertEqual(
                    deferredToken,
                    latest.token,
                    "Seq \(seq) [\(label)]: deferred running confirmation token \(deferredToken) != latest accepted token \(latest.token)",
                    file: file,
                    line: line
                )
                XCTAssertEqual(
                    snap.state,
                    .running,
                    "Seq \(seq) [\(label)]: pendingRunningConfirmationToken set while state=\(snap.state)",
                    file: file,
                    line: line
                )
                XCTAssertTrue(
                    snap.deferredConfirmationHasPendingEvent,
                    "Seq \(seq) [\(label)]: deferred running confirmation for token \(latest.token) without any pending external event (notifiedToken=\(String(describing: snap.notifiedToken)))",
                    file: file,
                    line: line
                )
            } else {
                XCTAssertEqual(
                    snap.notifiedToken,
                    latest.token,
                    "Seq \(seq) [\(label)]: latest accepted start token \(latest.token) did not match notifiedToken \(String(describing: snap.notifiedToken)) (state=\(snap.state), inFlight=\(record.commandInFlightAtSnapshot))",
                    file: file,
                    line: line
                )
                XCTAssertEqual(
                    snap.notifiedState,
                    snap.state,
                    "Seq \(seq) [\(label)]: notifiedState \(String(describing: snap.notifiedState)) diverged from state \(snap.state) for token \(latest.token)",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - Last-accepted-command invariant: Last accepted command wins (surviving AND released sequences, including in-flight commands)

    func validateLastAcceptedCommandWins(
        seq: Int,
        wasReleased: Bool,
        finalOutputState: OutputState?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let st = lock.withLock { $0 }

        XCTAssertTrue(
            st.acceptanceViolations.isEmpty,
            "Seq \(seq): atomic command acceptance violations: \(st.acceptanceViolations)",
            file: file,
            line: line
        )

        var prevToken: UInt64 = 0
        var prevState: OutputState? = nil

        for obs in st.observations {
            guard let acceptedWanted = st.acceptedByToken[obs.token] else {
                XCTFail("Seq \(seq): observed unaccepted/stale token \(obs.token) (state=\(obs.state))", file: file, line: line)
                return
            }
            XCTAssertGreaterThanOrEqual(
                obs.token,
                prevToken,
                "Seq \(seq): onState token regressed from \(prevToken) to \(obs.token) (\(obs.state))",
                file: file,
                line: line
            )
            if obs.token == prevToken && obs.state == prevState {
                XCTFail("Seq \(seq): duplicate consecutive notification (\(obs.token), \(obs.state))", file: file, line: line)
            }
            if acceptedWanted {
                XCTAssertNotEqual(
                    obs.state,
                    .stopped,
                    "Seq \(seq): start token \(obs.token) must never report .stopped (wasReleased=\(wasReleased))",
                    file: file,
                    line: line
                )
            } else {
                XCTAssertEqual(
                    obs.state,
                    .stopped,
                    "Seq \(seq): stop token \(obs.token) reported \(obs.state) instead of .stopped (wasReleased=\(wasReleased))",
                    file: file,
                    line: line
                )
            }
            if let latest = st.latestAccepted {
                XCTAssertLessThanOrEqual(
                    obs.token,
                    latest.token,
                    "Seq \(seq): observed token \(obs.token) exceeded latest accepted token \(latest.token)",
                    file: file,
                    line: line
                )
            }
            prevToken = obs.token
            prevState = obs.state
        }

        if wasReleased {
            guard let releaseBoundary = st.releaseBoundary else {
                XCTFail("Seq \(seq): missing atomic release boundary snapshot", file: file, line: line)
                return
            }
            guard let deinitBoundary = st.deinitBoundary else {
                XCTFail("Seq \(seq): missing atomic deinit boundary snapshot", file: file, line: line)
                return
            }
            // Validate BOTH the release snapshot (even when a command is in flight!)
            // AND the deinit teardown snapshot against their exact latest accepted token and intent.
            assertSnapshotMatchesExactLatestAccepted(
                seq: seq,
                label: "release",
                record: releaseBoundary,
                file: file,
                line: line
            )
            assertSnapshotMatchesExactLatestAccepted(
                seq: seq,
                label: "deinit",
                record: deinitBoundary,
                file: file,
                line: line
            )
            if let maxCompleted = st.maxCompletedSentToken {
                let deinitToken = deinitBoundary.latestAcceptedAtSnapshot?.token ?? 0
                XCTAssertGreaterThanOrEqual(
                    deinitToken,
                    maxCompleted,
                    "Seq \(seq): completed command token \(maxCompleted) was not accepted before deinit (latestAccepted=\(deinitToken))",
                    file: file,
                    line: line
                )
            }
        } else if let finalState = finalOutputState {
            guard let latest = st.latestAccepted else {
                XCTFail("Seq \(seq): surviving sequence has no accepted command", file: file, line: line)
                return
            }
            XCTAssertEqual(
                latest.token,
                st.lastToken,
                "Seq \(seq): latest accepted token \(latest.token) != last issued token \(st.lastToken)",
                file: file,
                line: line
            )
            XCTAssertEqual(
                latest.wanted,
                st.lastWanted,
                "Seq \(seq): latest accepted intent \(latest.wanted) != last issued intent \(st.lastWanted)",
                file: file,
                line: line
            )
            XCTAssertEqual(
                st.observations.last?.token,
                latest.token,
                "Seq \(seq): stale token won (lastObs=\(String(describing: st.observations.last)), latestAccepted=\(latest))",
                file: file,
                line: line
            )
            XCTAssertEqual(
                st.observations.last?.state,
                finalState,
                "Seq \(seq): final onState diverged from output.state",
                file: file,
                line: line
            )
            if !latest.wanted {
                XCTAssertEqual(finalState, .stopped, "Seq \(seq): last accepted stop command did not win", file: file, line: line)
            } else {
                XCTAssertNotEqual(finalState, .stopped, "Seq \(seq): last accepted start command did not win", file: file, line: line)
            }
        }
    }

    func validateDeinitBoundaryAfterSurvivingSequence(
        seq: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let st = lock.withLock { $0 }
        guard let deinitBoundary = st.deinitBoundary else {
            XCTFail("Seq \(seq): missing deinit boundary snapshot on surviving sequence", file: file, line: line)
            return
        }
        assertSnapshotMatchesExactLatestAccepted(
            seq: seq,
            label: "surviving-deinit",
            record: deinitBoundary,
            file: file,
            line: line
        )
    }

    func noteServiceRestartDelivered() {
        lock.withLock { st in
            st.pendingDeliveredServiceRestarts += 1
        }
    }

    // MARK: - Truthful-state invariant: Truthful state reports against effective device state at each triggering observation

    private static func isValidDescriptor(_ descriptor: AudioDeviceDescriptor?) -> Bool {
        guard let descriptor else { return false }
        return descriptor.isAlive
            && descriptor.outputChannels >= 2
            && descriptor.sampleRate > 0
            && descriptor.streamFormatValid
    }

    func validateTruthfulStateReports(
        seq: Int,
        wasReleased: Bool,
        autoReopen: Bool,
        backend: FakeOutputBackend,
        output: BlackHoleOutput?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let st = lock.withLock { $0 }
        let units = backend.openedUnits

        struct CommittedRun {
            let unit: FakeOutputUnit
            let lifetimeID: UInt64
            let firstCommittedNs: UInt64
            let lastRunningPublishedNs: UInt64
        }

        struct StartingEpisode {
            let startedNs: UInt64
            let token: UInt64
            let fromCommittedUnit: FakeOutputUnit?
            let initialWatchedDeviceID: AudioObjectID?
            let initialWatchedLifetimeID: UInt64?
        }

        struct MissingEpisode {
            let missingPublishedNs: UInt64
            let evidenceFloorNs: UInt64
            let lostDeviceID: AudioObjectID?
            let lostLifetimeID: UInt64?
        }

        var currentRun: CommittedRun? = nil
        var currentStarting: StartingEpisode? = nil
        var currentMissing: MissingEpisode? = nil
        var lastReturnedWatchedDeviceID: AudioObjectID? = nil
        var lastReturnedWatchedLifetimeID: UInt64? = nil
        var committedLifetimeIDs: Set<UInt64> = []
        var consumedReturnLifetimeIDs: Set<UInt64> = []
        var lastMissingIndex: Int? = nil

        for (idx, notification) in st.notifications.enumerated() {
            switch notification {
            case .deviceReturned(let enqueuedNs):
                // Must fire ONLY while in a `.deviceMissing` episode (never while stopped, running, or starting).
                guard let missing = currentMissing else {
                    XCTFail(
                        "Seq \(seq): onDeviceReturned at \(enqueuedNs) fired outside a .deviceMissing episode (run=\(currentRun != nil), starting=\(currentStarting != nil))",
                        file: file,
                        line: line
                    )
                    return
                }

                // Locate the latest loss event in [missing.evidenceFloorNs, missing.missingPublishedNs]
                // so a device lifetime killed by that loss cannot justify a return and historical prior
                // lifetimes are excluded (while still permitting AudioObjectID reuse after a service restart).
                var returnFloorNs = missing.evidenceFloorNs
                var killedLifetimeByLatestLoss: UInt64? = nil
                for ev in st.worldEvents where ev.startNs <= missing.missingPublishedNs && ev.endNs >= missing.evidenceFloorNs {
                    switch ev.kind {
                    case .deviceAbsent, .deviceReplaced, .serviceRestarted:
                        returnFloorNs = ev.startNs
                        killedLifetimeByLatestLoss = ev.beforeLifetimeID
                    case .devicePresent, .rateOrBufferChanged:
                        break
                    }
                }

                // Match the earliest specific, fresh, uncommitted, unconsumed device lifetime
                // that was ACTUALLY observed valid and verified alive by DeviceWatch immediately
                // before `onDeviceReturned` was enqueued.
                let sortedLifetimes = st.deviceLifetimes.sorted {
                    if $0.appearedStartNs != $1.appearedStartNs {
                        return $0.appearedStartNs < $1.appearedStartNs
                    }
                    return $0.lifetimeID < $1.lifetimeID
                }
                let matchingLifetime = sortedLifetimes.first { life in
                    guard life.lifetimeID != missing.lostLifetimeID,
                          life.lifetimeID != killedLifetimeByLatestLoss,
                          !committedLifetimeIDs.contains(life.lifetimeID),
                          !consumedReturnLifetimeIDs.contains(life.lifetimeID),
                          life.appearedStartNs <= enqueuedNs else {
                        return false
                    }
                    // Require a triggering findDevice observation seeing this device valid in
                    // [max(missing.evidenceFloorNs, life.appearedStartNs), enqueuedNs] AND a controlQueue
                    // post-install isDeviceAlive(deviceID, true) in [max(missing.missingPublishedNs, life.appearedStartNs), enqueuedNs].
                    let findFloor = max(missing.evidenceFloorNs, life.appearedStartNs)
                    let observedValidFind = st.allObservations.contains { obs in
                        guard obs.ns >= findFloor && obs.ns <= enqueuedNs else { return false }
                        if let diedEnd = life.diedEndNs, obs.ns > diedEnd { return false }
                        if case .findDevice(let desc) = obs.kind,
                           Self.isValidDescriptor(desc),
                           desc?.deviceID == life.deviceID {
                            return true
                        }
                        return false
                    }
                    guard observedValidFind else { return false }

                    let aliveFloor = max(missing.missingPublishedNs, life.appearedStartNs)
                    let latestCtrlAliveForDevice = st.controlObservations.last { obs in
                        guard obs.ns >= aliveFloor && obs.ns <= enqueuedNs else { return false }
                        if case .isDeviceAlive(let devID, _) = obs.kind, devID == life.deviceID {
                            return true
                        }
                        return false
                    }
                    guard let aliveObs = latestCtrlAliveForDevice,
                          case .isDeviceAlive(_, let wasAlive) = aliveObs.kind,
                          wasAlive else {
                        return false
                    }
                    let aliveAtEnqueue = (life.diedStartNs == nil || enqueuedNs < life.diedStartNs!)
                    return aliveAtEnqueue || life.appearedEndNs >= returnFloorNs
                }

                guard let matched = matchingLifetime else {
                    XCTFail(
                        "Seq \(seq): onDeviceReturned at \(enqueuedNs) lacked a fresh live device lifetime confirmed by triggering observation and post-install liveness read (floor=\(returnFloorNs), lostLID=\(String(describing: missing.lostLifetimeID)), killedLID=\(String(describing: killedLifetimeByLatestLoss)), committed=\(committedLifetimeIDs), consumed=\(consumedReturnLifetimeIDs))",
                        file: file,
                        line: line
                    )
                    return
                }
                consumedReturnLifetimeIDs.insert(matched.lifetimeID)
                lastReturnedWatchedDeviceID = matched.deviceID
                lastReturnedWatchedLifetimeID = matched.lifetimeID

            case .state(let token, let state, let publishedNs):
                switch state {
                case .failed(let reason):
                    XCTFail("Seq \(seq): unexpected .failed(\(reason)) with no injected backend errors", file: file, line: line)

                case .stopped:
                    currentRun = nil
                    currentStarting = nil
                    currentMissing = nil
                    lastReturnedWatchedDeviceID = nil
                    lastReturnedWatchedLifetimeID = nil

                case .starting:
                    if let prevRun = currentRun {
                        // `.running(U) -> .starting` rebuild MUST match the effective device state
                        // at its LATEST triggering `controlQueue` `findDevice` observation in
                        // `(prevRun.lastRunningPublishedNs, publishedNs]`.
                        // A rate/buffer change followed by restoration to `U`'s committed rate/buffer
                        // before the triggering observation justifies NOTHING.
                        let U = prevRun.unit
                        let triggeringFind = st.controlObservations.last { obs in
                            guard obs.ns > prevRun.lastRunningPublishedNs && obs.ns <= publishedNs else {
                                return false
                            }
                            if case .findDevice = obs.kind { return true }
                            return false
                        }

                        var rebuildJustified = false
                        var rebuildTargetID: AudioObjectID? = nil
                        var rebuildTargetLifetimeID: UInt64? = nil
                        var observedSummary = "none"
                        if let trig = triggeringFind, case .findDevice(let maybeDesc) = trig.kind {
                            if let desc = maybeDesc, Self.isValidDescriptor(desc) {
                                observedSummary = "dev=\(desc.deviceID) rate=\(desc.sampleRate) buf=\(desc.bufferFrameSize) @\(trig.ns)"
                                rebuildTargetID = desc.deviceID
                                rebuildTargetLifetimeID = st.deviceLifetimes.last { life in
                                    life.deviceID == desc.deviceID
                                        && life.appearedStartNs <= trig.ns
                                        && (life.diedEndNs == nil || trig.ns <= life.diedEndNs!)
                                }?.lifetimeID
                                rebuildJustified = (desc.deviceID != U.deviceID)
                                    || (desc.sampleRate != U.deviceSampleRate)
                                    || (desc.bufferFrameSize != U.deviceBufferFrames)
                            } else {
                                observedSummary = "absent/invalid(\(String(describing: maybeDesc?.deviceID))) @\(trig.ns)"
                            }
                        }

                        XCTAssertTrue(
                            rebuildJustified,
                            "Seq \(seq): token \(token) transitioned .running(unit dev=\(U.deviceID) rate=\(U.deviceSampleRate) buf=\(U.deviceBufferFrames)) -> .starting at \(publishedNs), but triggering observation was \(observedSummary) (restored or unchanged state justifies nothing)",
                            file: file,
                            line: line
                        )
                        currentRun = nil
                        currentMissing = nil
                        lastReturnedWatchedDeviceID = nil
                        lastReturnedWatchedLifetimeID = nil
                        currentStarting = StartingEpisode(
                            startedNs: publishedNs,
                            token: token,
                            fromCommittedUnit: U,
                            initialWatchedDeviceID: rebuildTargetID ?? U.deviceID,
                            initialWatchedLifetimeID: rebuildTargetLifetimeID ?? prevRun.lifetimeID
                        )
                    } else {
                        let inheritedWatch = lastReturnedWatchedDeviceID
                        let inheritedLifetime = lastReturnedWatchedLifetimeID
                        currentMissing = nil
                        currentStarting = StartingEpisode(
                            startedNs: publishedNs,
                            token: token,
                            fromCommittedUnit: nil,
                            initialWatchedDeviceID: inheritedWatch,
                            initialWatchedLifetimeID: inheritedLifetime
                        )
                    }

                case .running:
                    // Must transition from `.starting` (new commit) or `.running` (token update on same live unit).
                    if currentStarting == nil && currentRun == nil {
                        XCTFail(
                            "Seq \(seq): reported (\(token), .running) at \(publishedNs) without preceding .starting or .running",
                            file: file,
                            line: line
                        )
                        return
                    }

                    // Must be backed by an actual hardware-started live FakeOutputUnit that was NOT already stopped
                    // and whose specific device lifetime (covering unit creation/start) had NOT already died before `publishedNs`.
                    let justifyingMatch: (unit: FakeOutputUnit, life: DeviceLifetime)? = {
                        for unit in units {
                            if let prevRun = currentRun, unit !== prevRun.unit {
                                continue
                            }
                            if let oldUnit = currentStarting?.fromCommittedUnit, unit === oldUnit {
                                continue
                            }
                            guard let startNs = unit.hardwareStartCompletedNs, startNs <= publishedNs else {
                                continue
                            }
                            if let stopNs = unit.firstStopEnteredNs, publishedNs > stopNs {
                                continue
                            }
                            if let life = st.deviceLifetimes.last(where: { life in
                                life.deviceID == unit.deviceID
                                    && life.appearedStartNs <= unit.createdNs
                                    && (life.diedEndNs == nil || unit.createdNs <= life.diedEndNs!)
                                    && life.appearedStartNs <= publishedNs
                                    && (life.diedEndNs == nil || publishedNs <= life.diedEndNs!)
                            }) {
                                return (unit, life)
                            }
                        }
                        return nil
                    }()

                    guard let match = justifyingMatch else {
                        XCTFail(
                            "Seq \(seq): reported (\(token), .running) at \(publishedNs) without any live hardware-started unit for current device lifetime (units=\(units.count))",
                            file: file,
                            line: line
                        )
                        return
                    }
                    let liveUnit = match.unit
                    let liveLifetime = match.life

                    // For a new commit (`.starting -> .running`), verify the committing worker attempt's
                    // own latest discovery observation matched `liveUnit`'s exact deviceID, rate, and buffer.
                    if let ep = currentStarting {
                        let episodeAttempts = st.attempts.values
                            .filter { $0.beginNs >= ep.startedNs && $0.beginNs <= publishedNs }
                            .sorted { $0.beginNs < $1.beginNs }
                        guard let committingAttempt = episodeAttempts.last else {
                            XCTFail(
                                "Seq \(seq): reported (\(token), .running) at \(publishedNs) without any worker attempt launched in starting episode [\(ep.startedNs), \(publishedNs)]",
                                file: file,
                                line: line
                            )
                            return
                        }
                        let lastAttemptFind = committingAttempt.observations.last { obs in
                            guard obs.ns <= publishedNs else { return false }
                            if case .findDevice = obs.kind { return true }
                            return false
                        }
                        var commitObsValid = false
                        if let lf = lastAttemptFind,
                           case .findDevice(let maybeDesc) = lf.kind,
                           let desc = maybeDesc,
                           Self.isValidDescriptor(desc) {
                            commitObsValid = (desc.deviceID == liveUnit.deviceID)
                                && (desc.sampleRate == liveUnit.deviceSampleRate)
                                && (desc.bufferFrameSize == liveUnit.deviceBufferFrames)
                        }
                        XCTAssertTrue(
                            commitObsValid,
                            "Seq \(seq): reported (\(token), .running) on dev=\(liveUnit.deviceID) rate=\(liveUnit.deviceSampleRate) buf=\(liveUnit.deviceBufferFrames) at \(publishedNs), but committing worker attempt #\(committingAttempt.attemptID)'s latest discovery did not match",
                            file: file,
                            line: line
                        )
                    }

                    committedLifetimeIDs.insert(liveLifetime.lifetimeID)
                    let firstCommitNs = (currentRun?.unit === liveUnit) ? currentRun!.firstCommittedNs : publishedNs
                    currentRun = CommittedRun(
                        unit: liveUnit,
                        lifetimeID: liveLifetime.lifetimeID,
                        firstCommittedNs: firstCommitNs,
                        lastRunningPublishedNs: publishedNs
                    )
                    currentStarting = nil
                    currentMissing = nil
                    lastReturnedWatchedDeviceID = nil
                    lastReturnedWatchedLifetimeID = nil

                case .deviceMissing:
                    lastMissingIndex = idx

                    if let prevRun = currentRun {
                        // `.running(U) -> .deviceMissing`: MUST match either a handled service restart
                        // on `controlQueue` in `(prevRun.lastRunningPublishedNs, publishedNs]` OR the
                        // effective device state at the LATEST triggering `controlQueue` `findDevice`
                        // observation showing `U.deviceID` is absent, invalid, or replaced.
                        let U = prevRun.unit
                        let floorNs = prevRun.lastRunningPublishedNs
                        let handledRestart = st.controlObservations.contains { obs in
                            guard obs.ns > floorNs && obs.ns <= publishedNs else { return false }
                            if case .systemListenersReinstalledAfterRestart = obs.kind { return true }
                            return false
                        }

                        let triggeringFind = st.controlObservations.last { obs in
                            guard obs.ns > floorNs && obs.ns <= publishedNs else { return false }
                            if case .findDevice = obs.kind { return true }
                            return false
                        }

                        var obsShowsLoss = false
                        var obsDesc = "none"
                        if let tf = triggeringFind, case .findDevice(let maybeDesc) = tf.kind {
                            if let desc = maybeDesc, Self.isValidDescriptor(desc) {
                                obsDesc = "valid dev=\(desc.deviceID) @\(tf.ns)"
                                obsShowsLoss = (desc.deviceID != U.deviceID)
                            } else {
                                obsDesc = "absent/invalid(\(String(describing: maybeDesc?.deviceID))) @\(tf.ns)"
                                obsShowsLoss = true
                            }
                        }

                        XCTAssertTrue(
                            handledRestart || obsShowsLoss,
                            "Seq \(seq): reported (\(token), .deviceMissing) from .running(dev=\(U.deviceID)) at \(publishedNs) without service restart or triggering observation showing loss of \(U.deviceID) after \(floorNs) (latestCtrlFind=\(obsDesc))",
                            file: file,
                            line: line
                        )
                        currentRun = nil
                        currentStarting = nil
                        lastReturnedWatchedDeviceID = nil
                        lastReturnedWatchedLifetimeID = nil
                        currentMissing = MissingEpisode(
                            missingPublishedNs: publishedNs,
                            evidenceFloorNs: floorNs,
                            lostDeviceID: U.deviceID,
                            lostLifetimeID: prevRun.lifetimeID
                        )
                    } else if let ep = currentStarting {
                        // `.starting -> .deviceMissing`: Compare strictly against the effective device
                        // state at the triggering observation of THIS episode. Absence at episode start
                        // and superseded earlier losses/attempts justify NOTHING.
                        let episodeAttempts = st.attempts.values
                            .filter { $0.beginNs >= ep.startedNs && $0.beginNs <= publishedNs }
                            .sorted { $0.beginNs < $1.beginNs }
                        let latestAttempt = episodeAttempts.last

                        // 1. Check observations belonging strictly to the LATEST worker attempt in this episode.
                        var chosenByWorker: (deviceID: AudioObjectID, discoveredNs: UInt64)? = nil
                        var workerAdoptedDevice = false
                        var workerJustifiesMissing = false

                        if let attempt = latestAttempt {
                            let attemptObs = attempt.observations.filter { $0.ns <= publishedNs }
                            let firstFind = attemptObs.first { obs in
                                if case .findDevice = obs.kind { return true }
                                return false
                            }
                            let hasAliveCheck = attemptObs.contains { obs in
                                if case .isDeviceAlive = obs.kind { return true }
                                return false
                            }
                            if let ff = firstFind,
                               case .findDevice(let maybeDesc) = ff.kind,
                               let desc = maybeDesc,
                               Self.isValidDescriptor(desc) {
                                chosenByWorker = (desc.deviceID, ff.ns)
                                workerAdoptedDevice = hasAliveCheck
                            }

                            if let ff = firstFind {
                                if let chosen = chosenByWorker {
                                    if let lastObs = attemptObs.last, lastObs.ns > chosen.discoveredNs {
                                        switch lastObs.kind {
                                        case .isDeviceAlive(let devID, let alive):
                                            workerJustifiesMissing = (devID == chosen.deviceID && !alive)
                                        case .findDevice(let maybeDesc):
                                            if let desc = maybeDesc, Self.isValidDescriptor(desc) {
                                                workerJustifiesMissing = (desc.deviceID != chosen.deviceID)
                                            } else {
                                                workerJustifiesMissing = true
                                            }
                                        case .systemListenersReinstalledAfterRestart:
                                            workerJustifiesMissing = false
                                        }
                                    }
                                } else {
                                    // Initial discovery of this attempt saw nil/invalid; verify no later
                                    // observation of this attempt saw a valid device.
                                    let laterValid = attemptObs.contains { obs in
                                        guard obs.ns > ff.ns else { return false }
                                        if case .findDevice(let d) = obs.kind, Self.isValidDescriptor(d) {
                                            return true
                                        }
                                        return false
                                    }
                                    workerJustifiesMissing = !laterValid
                                }
                            }
                        }

                        // 2. Check for an unsuperseded service restart handled on `controlQueue` in this episode.
                        let latestRestartNs: UInt64? = st.controlObservations.last { obs in
                            guard obs.ns > ep.startedNs && obs.ns <= publishedNs else { return false }
                            if case .systemListenersReinstalledAfterRestart = obs.kind { return true }
                            return false
                        }?.ns
                        let restartJustifiesMissing: Bool
                        if let rNs = latestRestartNs {
                            let supersededByWorker = latestAttempt.map { $0.beginNs > rNs } ?? false
                            let supersededByLiveAdopt = st.controlObservations.contains { obs in
                                guard obs.ns > rNs && obs.ns <= publishedNs else { return false }
                                if case .isDeviceAlive(_, let alive) = obs.kind, alive { return true }
                                return false
                            }
                            restartJustifiesMissing = !supersededByWorker && !supersededByLiveAdopt
                        } else {
                            restartJustifiesMissing = false
                        }

                        // 3. Check the LATEST triggering `controlQueue` device observation, excluding
                        // any observation superseded by a newer worker attempt or adopted discovery.
                        let ctrlFloorNs: UInt64
                        if workerAdoptedDevice, let chosen = chosenByWorker {
                            ctrlFloorNs = chosen.discoveredNs
                        } else if let attempt = latestAttempt {
                            ctrlFloorNs = attempt.beginNs
                        } else {
                            ctrlFloorNs = ep.startedNs
                        }

                        let ctrlDeviceObs = st.controlObservations.filter { obs in
                            guard obs.ns > ctrlFloorNs && obs.ns <= publishedNs else { return false }
                            switch obs.kind {
                            case .findDevice, .isDeviceAlive:
                                return true
                            case .systemListenersReinstalledAfterRestart:
                                return false
                            }
                        }

                        var ctrlJustifiesMissing = false
                        if let lastCtrl = ctrlDeviceObs.last {
                            switch lastCtrl.kind {
                            case .isDeviceAlive(_, let alive):
                                ctrlJustifiesMissing = !alive
                            case .findDevice(let maybeDesc):
                                if let desc = maybeDesc, Self.isValidDescriptor(desc) {
                                    // A valid device observation justifies `.deviceMissing` ONLY when it
                                    // represents replacement of a DIFFERENT chosen/watched device for THIS episode.
                                    if let chosen = chosenByWorker {
                                        ctrlJustifiesMissing = (desc.deviceID != chosen.deviceID)
                                    } else {
                                        let replacedInitialWatch = ep.initialWatchedDeviceID.map { $0 != desc.deviceID } ?? false
                                        let replacedEarlierChosen = st.controlObservations.contains { earlier in
                                            guard earlier.ns > ep.startedNs && earlier.ns < lastCtrl.ns else { return false }
                                            if case .findDevice(let ed) = earlier.kind,
                                               let edesc = ed,
                                               Self.isValidDescriptor(edesc),
                                               edesc.deviceID != desc.deviceID {
                                                return true
                                            }
                                            return false
                                        }
                                        ctrlJustifiesMissing = replacedInitialWatch || replacedEarlierChosen
                                    }
                                } else {
                                    ctrlJustifiesMissing = true
                                }
                            case .systemListenersReinstalledAfterRestart:
                                ctrlJustifiesMissing = false
                            }
                        }

                        XCTAssertTrue(
                            workerJustifiesMissing || ctrlJustifiesMissing || restartJustifiesMissing,
                            "Seq \(seq): reported (\(token), .deviceMissing) from .starting(startedNs=\(ep.startedNs)) at \(publishedNs) without an unsuperseded triggering observation (latestAttempt=\(String(describing: latestAttempt?.attemptID)), chosenByWorker=\(String(describing: chosenByWorker?.deviceID)), workerAdopted=\(workerAdoptedDevice), ctrlFloor=\(ctrlFloorNs), ctrlObsCount=\(ctrlDeviceObs.count))",
                            file: file,
                            line: line
                        )
                        let chosenLifetimeID: UInt64?
                        if restartJustifiesMissing && !workerJustifiesMissing && !ctrlJustifiesMissing {
                            // When `.starting -> .deviceMissing` is triggered solely by an audio
                            // service restart on `controlQueue`, only the pre-restart lifetime was
                            // killed. Do not treat a brand-new post-restart lifetime peeked by the
                            // superseded worker during `backend.setDevices` as lost, or a legitimate
                            // immediate `onDeviceReturned` for the post-restart device is falsely rejected.
                            let latestRestartEvent = st.worldEvents.last { ev in
                                if case .serviceRestarted = ev.kind {
                                    return ev.startNs <= publishedNs && ev.endNs >= ep.startedNs
                                }
                                return false
                            }
                            chosenLifetimeID = latestRestartEvent?.beforeLifetimeID ?? ep.initialWatchedLifetimeID
                        } else if let chosen = chosenByWorker {
                            chosenLifetimeID = st.deviceLifetimes.last { life in
                                life.deviceID == chosen.deviceID
                                    && life.appearedStartNs <= chosen.discoveredNs
                                    && (life.diedEndNs == nil || chosen.discoveredNs <= life.diedEndNs!)
                            }?.lifetimeID
                        } else {
                            chosenLifetimeID = ep.initialWatchedLifetimeID
                        }
                        currentRun = nil
                        currentStarting = nil
                        lastReturnedWatchedDeviceID = nil
                        lastReturnedWatchedLifetimeID = nil
                        currentMissing = MissingEpisode(
                            missingPublishedNs: publishedNs,
                            evidenceFloorNs: ep.startedNs,
                            lostDeviceID: chosenByWorker?.deviceID ?? ep.initialWatchedDeviceID,
                            lostLifetimeID: chosenLifetimeID
                        )
                    } else {
                        XCTFail(
                            "Seq \(seq): reported (\(token), .deviceMissing) at \(publishedNs) from neither .running nor .starting",
                            file: file,
                            line: line
                        )
                        return
                    }
                }
            }
        }

        // Additional settled-truth assertions for surviving sequences.
        if !wasReleased, let output {
            let finalState = output.state
            let liveDesc = backend.currentDevices().first { $0.uid == BlackHoleOutput.requiredDeviceUID }
            let liveValid = liveDesc.map { $0.isAlive && $0.outputChannels >= 2 && $0.sampleRate > 0 && $0.streamFormatValid } ?? false
            let runningUnits = backend.openedUnits.filter { $0.isStarted }

            if !st.lastWanted {
                XCTAssertEqual(finalState, .stopped, file: file, line: line)
                XCTAssertTrue(runningUnits.isEmpty, "Seq \(seq): stopped output still has running units", file: file, line: line)
                XCTAssertFalse(mic_output_rt_is_render_enabled(output.testingRTState), file: file, line: line)
                XCTAssertEqual(output.metricsSnapshot().boundDeviceID, UInt32(kAudioObjectUnknown), file: file, line: line)
            } else if finalState == .running {
                XCTAssertTrue(liveValid, "Seq \(seq): settled .running when live device is missing/invalid", file: file, line: line)
                XCTAssertEqual(runningUnits.count, 1, "Seq \(seq): expected exactly 1 running unit", file: file, line: line)
                XCTAssertEqual(runningUnits.first?.deviceID, liveDesc?.deviceID, file: file, line: line)
                XCTAssertEqual(runningUnits.first?.deviceSampleRate, liveDesc?.sampleRate, file: file, line: line)
                XCTAssertEqual(runningUnits.first?.deviceBufferFrames, liveDesc?.bufferFrameSize, file: file, line: line)
                XCTAssertEqual(output.metricsSnapshot().boundDeviceID, liveDesc?.deviceID, file: file, line: line)
                XCTAssertEqual(output.metricsSnapshot().deviceSampleRate, liveDesc?.sampleRate, file: file, line: line)
                XCTAssertTrue(mic_output_rt_is_render_enabled(output.testingRTState), file: file, line: line)
            } else if finalState == .deviceMissing {
                XCTAssertTrue(runningUnits.isEmpty, "Seq \(seq): missing output still has running units", file: file, line: line)
                XCTAssertFalse(mic_output_rt_is_render_enabled(output.testingRTState), file: file, line: line)
                XCTAssertEqual(output.metricsSnapshot().boundDeviceID, UInt32(kAudioObjectUnknown), file: file, line: line)
                if liveValid {
                    XCTAssertFalse(autoReopen, "Seq \(seq): autoReopen should have recovered live device", file: file, line: line)
                    // Require a `.deviceReturned` STRICTLY AFTER the final `.deviceMissing` (not a historical return!).
                    guard let missingIdx = lastMissingIndex else {
                        XCTFail("Seq \(seq): settled .deviceMissing without recorded .deviceMissing notification", file: file, line: line)
                        return
                    }
                    let returnedAfterThisMissing = st.notifications[(missingIdx + 1)...].contains { n in
                        if case .deviceReturned = n { return true }
                        return false
                    }
                    XCTAssertTrue(
                        returnedAfterThisMissing,
                        "Seq \(seq): live device exists after final .deviceMissing (idx=\(missingIdx)), but no subsequent onDeviceReturned fired",
                        file: file,
                        line: line
                    )
                }
            } else {
                XCTFail("Seq \(seq): unexpected terminal state \(finalState) when wanted=true", file: file, line: line)
            }
        }
    }
}

final class BlackHoleOutputStressTests: XCTestCase {
    private enum OwnerReleaseMode {
        case none
        case directMidFlight
        case inStreamEvent
        case inOnState
        case inStopAndWaitWillStop
    }

    private final class OwnerBox: @unchecked Sendable {
        var output: BlackHoleOutput?
        weak var weakOutput: BlackHoleOutput?
    }

    private struct StreamBalanceState: Sendable {
        var active = false
        var violation: String? = nil
    }

    func test2000RandomSequencesAgainstFakeBackend() {
        continueAfterFailure = false
        let totalSequences = 2000
        let seed: UInt64 = 0x53_4B_59_4D_49_43_30_31
        var rng = SplitMix64(seed: seed)

        let rates: [Double] = [44_100, 48_000, 96_000]
        let buffers: [UInt32] = [256, 512]
        let raceQueueA = DispatchQueue(label: "test.stress.raceA", attributes: .concurrent)
        let raceQueueB = DispatchQueue(label: "test.stress.raceB", attributes: .concurrent)

        var ownerReleaseCount = 0
        var inFlightCommandReleaseCount = 0
        var blockedOpenTotal = 0
        var blockedStartTotal = 0
        var blockedOpenAliveOnlyLosses = 0
        var blockedStartAliveOnlyLosses = 0
        var blockedStartQueuedRateAliveOnlyLosses = 0
        var blockedOpenABDeadLosses = 0
        var blockedStartABDeadLosses = 0
        var serviceRestartReusedIDs = 0
        var blockedInstallRestartSameIDLosses = 0
        var restoredRateChangeBursts = 0
        var verifiedLongOpenBlocks = 0
        var verifiedLongStartBlocks = 0
        var minMeasuredLongBlockHoldMs = Double.greatestFiniteMagnitude
        var willStartLossChecks = 0
        var globalMaxPullGapMs: Double = 0

        for seq in 0..<totalSequences {
            let autoReopen = (seq % 2 == 0)
            let releaseMode: OwnerReleaseMode
            let releaseRoll = rng.nextInt(upperBound: 100)
            if releaseRoll < 5 {
                releaseMode = .directMidFlight
            } else if releaseRoll < 10 {
                releaseMode = .inStreamEvent
            } else if releaseRoll < 14 {
                releaseMode = .inOnState
            } else if releaseRoll < 17 {
                releaseMode = .inStopAndWaitWillStop
            } else {
                releaseMode = .none
            }

            // Deterministically schedule guaranteed acknowledged-entry >115 ms long blocks
            // (half on openUnit, half on unit.start()) and loss-during-.willStart checks.
            let scheduleLongOpenBlock = (releaseMode == .none) && (seq % 100 == 0)
            let scheduleLongStartBlock = (releaseMode == .none) && (seq % 100 == 50)
            let scheduleWillStartLoss = (releaseMode == .none) && (seq % 97 == 13)

            let backend = FakeOutputBackend()
            backend.setDriveRenderCallbacks(true)
            let audit = IndependentAuditLog()
            let worldLock = OSAllocatedUnfairLock<Bool>(initialState: false) // protects devicePresent consistency with backend.setDevices

            var nextDeviceID: AudioObjectID = 100
            var seenDeviceIDs: Set<AudioObjectID> = []
            var currentRate = rates[rng.nextInt(upperBound: rates.count)]
            var currentBuffer = buffers[rng.nextInt(upperBound: buffers.count)]
            var devicePresent = rng.nextBool(percentTrue: 85)
            if devicePresent {
                seenDeviceIDs.insert(nextDeviceID)
                let desc = makeBlackHoleDescriptor(
                    id: nextDeviceID,
                    isAlive: true,
                    sampleRate: currentRate,
                    bufferFrameSize: currentBuffer
                )
                backend.setDevices([desc])
                worldLock.withLock { $0 = true }
                audit.recordInitialDeviceState(valid: true, descriptor: desc)
            } else {
                backend.setDevices([])
                worldLock.withLock { $0 = false }
                audit.recordInitialDeviceState(valid: false, descriptor: nil)
            }

            let openGate = BlockGate()
            let startGate = BlockGate()
            let listenerInstallGate = BlockGate()
            backend.setFindDeviceResultHook { result in
                audit.recordFindDeviceObservation(
                    result,
                    workerAttemptID: BlackHoleOutput.testingCurrentWorkerAttemptID
                )
            }
            backend.setIsDeviceAliveResultHook { deviceID, alive in
                audit.recordIsDeviceAliveObservation(
                    deviceID: deviceID,
                    alive: alive,
                    workerAttemptID: BlackHoleOutput.testingCurrentWorkerAttemptID
                )
            }
            backend.setSystemListenerHook { _ in
                audit.recordSystemListenerInstall()
            }
            backend.setDeviceListenerHook { _, _ in
                // Block strictly openQueue worker installs so controlQueue watches and deinit never stall.
                if BlackHoleOutput.testingCurrentWorkerAttemptID != nil {
                    listenerInstallGate.waitIfArmed()
                }
            }
            backend.setOpenHook { _ in
                openGate.waitIfArmed()
            }
            backend.setStartHook { _ in
                startGate.waitIfArmed()
            }

            let ownerLock = OSAllocatedUnfairLock<OwnerBox>(initialState: OwnerBox())
            let streamBalanceLock = OSAllocatedUnfairLock<StreamBalanceState>(initialState: StreamBalanceState())
            let deinitCompletedSem = DispatchSemaphore(value: 0)
            let workerGroup = DispatchGroup()

            let willStartGateEnter = DispatchSemaphore(value: 0)
            let willStartGateRelease = DispatchSemaphore(value: 0)
            let armWillStartLossGate = OSAllocatedUnfairLock<Bool>(initialState: false)
            let armStopWillStopRelease = OSAllocatedUnfairLock<Bool>(initialState: false)

            let pullMonitor = PullContinuityMonitor()
            let targetReleaseEventIndex = 1 + rng.nextInt(upperBound: 3)
            let streamEventCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
            let stateEventCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

            let releaseOwnerIfNeeded: @Sendable () -> Bool = {
                let dropped: BlackHoleOutput? = ownerLock.withLock { box in
                    guard let existing = box.output else { return nil }
                    box.output = nil
                    return existing
                }
                guard let outputToDrop = dropped else { return false }
                // Measure pull gap strictly up to the exact release boundary (including release tail!).
                _ = pullMonitor.markDetachedAndFinalize()
                // Atomically snapshot state and latest accepted command under BlackHoleOutput's lock,
                // even while another thread has a command in flight!
                outputToDrop.testingObserveBoundarySnapshot { snapshot in
                    audit.recordReleaseOwnerSnapshot(snapshot)
                }
                // `outputToDrop` drops out of scope right here outside `ownerLock`.
                return true
            }

            do {
                let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
                ownerLock.withLock { box in
                    box.output = output
                    box.weakOutput = output
                }

                output.testingOnCommandAccepted = { token, wanted in
                    audit.recordCommandAccepted(token: token, wanted: wanted)
                }
                output.testingOnDeinitSnapshot = { snapshot in
                    audit.recordDeinitSnapshot(snapshot)
                }
                output.testingOnDeinitCompleted = {
                    deinitCompletedSem.signal()
                }
                output.testingOnWorkerBegin = { attemptID in
                    workerGroup.enter()
                    audit.recordWorkerBegin(attemptID: attemptID)
                }
                output.testingOnWorkerEnd = { attemptID in
                    audit.recordWorkerEnd(attemptID: attemptID)
                    workerGroup.leave()
                }
                output.testingOnPublishedNotification = { notification in
                    audit.recordPublishedNotification(notification)
                }

                output.onStreamEvent = { event in
                    streamBalanceLock.withLock { st in
                        switch event {
                        case .willStart:
                            if st.active {
                                st.violation = "Double .willStart without intervening .willStop"
                            }
                            st.active = true
                        case .willStop:
                            if !st.active {
                                st.violation = "Unmatched .willStop without prior .willStart"
                            }
                            st.active = false
                        }
                    }

                    if case .willStart(_, let onDevice) = event, onDevice {
                        let shouldGate = armWillStartLossGate.withLock { armed -> Bool in
                            guard armed else { return false }
                            armed = false
                            return true
                        }
                        if shouldGate {
                            willStartGateEnter.signal()
                            willStartGateRelease.wait()
                        }
                    }

                    if case .willStop = event, releaseMode == .inStopAndWaitWillStop {
                        let shouldRelease = armStopWillStopRelease.withLock { armed -> Bool in
                            guard armed else { return false }
                            armed = false
                            return true
                        }
                        if shouldRelease {
                            _ = releaseOwnerIfNeeded()
                        }
                    }

                    if releaseMode == .inStreamEvent {
                        let count = streamEventCounter.withLock { c -> Int in
                            c += 1
                            return c
                        }
                        if count == targetReleaseEventIndex {
                            _ = releaseOwnerIfNeeded()
                        }
                    }
                }

                output.onState = { _, _ in
                    if releaseMode == .inOnState {
                        let count = stateEventCounter.withLock { c -> Int in
                            c += 1
                            return c
                        }
                        if count == targetReleaseEventIndex {
                            _ = releaseOwnerIfNeeded()
                        }
                    }
                }

                output.onDeviceReturned = {
                    guard autoReopen else { return }
                    guard let targetOutput = ownerLock.withLock({ $0.output }) else { return }
                    guard audit.lastWanted, !audit.isReleased else { return }
                    let validNow = worldLock.withLock { $0 }
                    guard let tok = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: validNow) else { return }
                    targetOutput.setRunning(true, token: tok)
                    audit.finishCommand(token: tok)
                }

                // Attach pull callback for the lifetime of the sequence to assert max gap <= 100 ms.
                pullMonitor.markAttached()
                output.replacePull { samples, frames, format in
                    pullMonitor.recordPull()
                    let total = frames * format.channels
                    if total > 0 {
                        samples[0] = 512
                    }
                }

                // Ensure every sequence has at least one accepted command.
                let initialStart = rng.nextBool(percentTrue: 85)
                let validNow = worldLock.withLock { $0 }
                if let t = audit.allocateAndBeginCommand(wanted: initialStart, deviceValidNow: validNow) {
                    output.setRunning(initialStart, token: t)
                    audit.finishCommand(token: t)
                }
            }

            // Optional deterministic >115 ms acknowledged-entry long block check on openUnit or unit.start().
            if (scheduleLongOpenBlock || scheduleLongStartBlock),
               let liveOutput = ownerLock.withLock({ $0.output }) {
                // Stop first so a fresh start is guaranteed to enter openUnit / unit.start().
                if let stopTok = audit.allocateAndBeginCommand(wanted: false, deviceValidNow: worldLock.withLock { $0 }) {
                    liveOutput.stopAndWait(token: stopTok)
                    audit.finishCommand(token: stopTok)
                }
                XCTAssertEqual(workerGroup.wait(timeout: .now() + 10.0), .success, "Seq \(seq): worker did not finish before long block")

                // Ensure a fresh valid device is present.
                let killedID: AudioObjectID? = devicePresent ? nextDeviceID : nil
                nextDeviceID &+= 1
                let desc = makeBlackHoleDescriptor(
                    id: nextDeviceID,
                    isAlive: true,
                    sampleRate: currentRate,
                    bufferFrameSize: currentBuffer
                )
                let mutStart = DispatchTime.now().uptimeNanoseconds
                worldLock.withLock { valid in
                    backend.setDevices([desc])
                    valid = true
                }
                devicePresent = true
                backend.emitSystemEvent(.deviceListChanged)
                let mutEnd = DispatchTime.now().uptimeNanoseconds
                audit.recordWorldEvent(
                    startNs: mutStart,
                    endNs: mutEnd,
                    kind: killedID != nil
                        ? .deviceReplaced(killedID: killedID, newID: nextDeviceID, rate: currentRate, buffer: currentBuffer)
                        : .devicePresent(deviceID: nextDeviceID, rate: currentRate, buffer: currentBuffer)
                )

                let targetGate = scheduleLongOpenBlock ? openGate : startGate
                let entryAck = targetGate.armWithEntryAck()
                if let startTok = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: true) {
                    liveOutput.setRunning(true, token: startTok)
                    audit.finishCommand(token: startTok)
                }

                // Require ACKNOWLEDGED gate entry before measuring hold duration!
                XCTAssertEqual(
                    entryAck.wait(timeout: .now() + 10.0),
                    .success,
                    "Seq \(seq): long block gate (\(scheduleLongOpenBlock ? "open" : "start")) was never entered"
                )
                let holdStartNs = DispatchTime.now().uptimeNanoseconds
                usleep(120_000)
                let measuredHoldMs = Double(DispatchTime.now().uptimeNanoseconds - holdStartNs) / 1_000_000.0
                let gateReportedHoldMs = targetGate.releaseAll()
                let effectiveHoldMs = max(measuredHoldMs, gateReportedHoldMs)
                XCTAssertGreaterThanOrEqual(
                    effectiveHoldMs,
                    110.0,
                    "Seq \(seq): measured hold duration \(effectiveHoldMs) ms was below 110 ms"
                )
                if effectiveHoldMs < minMeasuredLongBlockHoldMs {
                    minMeasuredLongBlockHoldMs = effectiveHoldMs
                }
                if scheduleLongOpenBlock {
                    verifiedLongOpenBlocks += 1
                } else {
                    verifiedLongStartBlocks += 1
                }
            }

            // Optional deterministic loss-during-.willStart check inside the stress suite.
            if scheduleWillStartLoss,
               let liveOutput = ownerLock.withLock({ $0.output }) {
                if let stopTok = audit.allocateAndBeginCommand(wanted: false, deviceValidNow: worldLock.withLock { $0 }) {
                    liveOutput.stopAndWait(token: stopTok)
                    audit.finishCommand(token: stopTok)
                }
                XCTAssertEqual(workerGroup.wait(timeout: .now() + 10.0), .success)

                let killedID: AudioObjectID? = devicePresent ? nextDeviceID : nil
                nextDeviceID &+= 1
                let desc = makeBlackHoleDescriptor(
                    id: nextDeviceID,
                    isAlive: true,
                    sampleRate: currentRate,
                    bufferFrameSize: currentBuffer
                )
                let mutStart = DispatchTime.now().uptimeNanoseconds
                worldLock.withLock { valid in
                    backend.setDevices([desc])
                    valid = true
                }
                devicePresent = true
                backend.emitSystemEvent(.deviceListChanged)
                let mutEnd = DispatchTime.now().uptimeNanoseconds
                audit.recordWorldEvent(
                    startNs: mutStart,
                    endNs: mutEnd,
                    kind: killedID != nil
                        ? .deviceReplaced(killedID: killedID, newID: nextDeviceID, rate: currentRate, buffer: currentBuffer)
                        : .devicePresent(deviceID: nextDeviceID, rate: currentRate, buffer: currentBuffer)
                )

                armWillStartLossGate.withLock { $0 = true }
                if let startTok = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: true) {
                    liveOutput.setRunning(true, token: startTok)
                    audit.finishCommand(token: startTok)
                }

                XCTAssertEqual(
                    willStartGateEnter.wait(timeout: .now() + 10.0),
                    .success,
                    "Seq \(seq): did not enter .willStart loss gate"
                )
                let lossStart = DispatchTime.now().uptimeNanoseconds
                let losingID = nextDeviceID
                worldLock.withLock { valid in
                    backend.setDevices([])
                    valid = false
                }
                devicePresent = false
                backend.emitSystemEvent(.deviceListChanged)
                let lossEnd = DispatchTime.now().uptimeNanoseconds
                audit.recordWorldEvent(startNs: lossStart, endNs: lossEnd, kind: .deviceAbsent(killedID: losingID))
                willStartGateRelease.signal()
                willStartLossChecks += 1
            }

            let stepCount = 5 + rng.nextInt(upperBound: 7)
            let directReleaseStep = (releaseMode == .directMidFlight)
                ? (1 + rng.nextInt(upperBound: max(1, stepCount - 1)))
                : -1

            for step in 0..<stepCount {
                if audit.isReleased {
                    break
                }

                if step == directReleaseStep {
                    _ = releaseOwnerIfNeeded()
                    break
                }

                let op = rng.nextInt(upperBound: 100)
                let stillOwned: Bool = {
                    guard let liveOutput = ownerLock.withLock({ $0.output }) else { return false }

                    switch op {
                    case 0..<16:
                        // Start command (+ occasional duplicate/stale token right after that MUST be ignored)
                        let sendStale = rng.nextBool(percentTrue: 30)
                        let validNow = worldLock.withLock { $0 }
                        if let t = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: validNow) {
                            liveOutput.setRunning(true, token: t)
                            audit.finishCommand(token: t)
                            if sendStale {
                                liveOutput.setRunning(false, token: t) // duplicate token must be ignored
                                if t > 1 {
                                    liveOutput.setRunning(false, token: t - 1) // stale token must be ignored
                                }
                            }
                        }

                    case 16..<18:
                        // Random event: old-gen worker blocked in installDeviceListeners,
                        // audio service restarts with the SAME AudioObjectID, new device is watched,
                        // old installation finishes and cleans up, then device dies with ONLY deviceIsAliveChanged.
                        openGate.releaseAll()
                        startGate.releaseAll()
                        listenerInstallGate.releaseAll()
                        if let stopTok = audit.allocateAndBeginCommand(wanted: false, deviceValidNow: worldLock.withLock { $0 }) {
                            liveOutput.stopAndWait(token: stopTok)
                            audit.finishCommand(token: stopTok)
                        }
                        if audit.isReleased { return false }
                        XCTAssertEqual(workerGroup.wait(timeout: .now() + 10.0), .success, "Seq \(seq): worker did not settle before blocked listener install restart")
                        if audit.isReleased { return false }

                        let killedBeforeInstall: AudioObjectID? = devicePresent ? nextDeviceID : nil
                        nextDeviceID &+= 1
                        let reusedID = nextDeviceID
                        seenDeviceIDs.insert(reusedID)
                        let rate = currentRate
                        let buf = currentBuffer
                        let prepStart = DispatchTime.now().uptimeNanoseconds
                        worldLock.withLock { valid in
                            backend.setDevices([
                                makeBlackHoleDescriptor(
                                    id: reusedID,
                                    isAlive: true,
                                    sampleRate: rate,
                                    bufferFrameSize: buf
                                )
                            ])
                            valid = true
                        }
                        devicePresent = true
                        backend.emitSystemEvent(.deviceListChanged)
                        let prepEnd = DispatchTime.now().uptimeNanoseconds
                        audit.recordWorldEvent(
                            startNs: prepStart,
                            endNs: prepEnd,
                            kind: killedBeforeInstall != nil
                                ? .deviceReplaced(killedID: killedBeforeInstall, newID: reusedID, rate: rate, buffer: buf)
                                : .devicePresent(deviceID: reusedID, rate: rate, buffer: buf)
                        )

                        let entryAck = listenerInstallGate.armWithEntryAck()
                        let oldStartTok = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: true)
                        if let oldStartTok {
                            liveOutput.setRunning(true, token: oldStartTok)
                            audit.finishCommand(token: oldStartTok)
                        }

                        var enteredInstall = false
                        let enterDeadline = Date().addingTimeInterval(2.0)
                        while !audit.isReleased && Date() < enterDeadline {
                            if entryAck.wait(timeout: .now() + .milliseconds(2)) == .success {
                                enteredInstall = true
                                break
                            }
                        }
                        if audit.isReleased { return false }
                        XCTAssertTrue(enteredInstall, "Seq \(seq): worker did not enter blocked installDeviceListeners gate")

                        // Audio service restarts with the EXACT SAME AudioObjectID!
                        let restartStart = DispatchTime.now().uptimeNanoseconds
                        worldLock.withLock { valid in
                            backend.setDevices([
                                makeBlackHoleDescriptor(
                                    id: reusedID,
                                    isAlive: true,
                                    sampleRate: rate,
                                    bufferFrameSize: buf
                                )
                            ])
                            valid = true
                        }
                        devicePresent = true
                        backend.emitSystemEvent(.audioServiceRestarted) {
                            audit.noteServiceRestartDelivered()
                        }
                        let restartEnd = DispatchTime.now().uptimeNanoseconds
                        audit.recordWorldEvent(
                            startNs: restartStart,
                            endNs: restartEnd,
                            kind: .serviceRestarted(
                                killedID: reusedID,
                                replacementID: reusedID,
                                rate: rate,
                                buffer: buf
                            )
                        )
                        serviceRestartReusedIDs += 1

                        if autoReopen {
                            let restarted = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                                audit.isReleased
                                    || (liveOutput.state == .starting
                                        && audit.lastToken > (oldStartTok ?? 0)
                                        && backend.activeDeviceListenerIDs == [reusedID])
                            }
                            if audit.isReleased { return false }
                            XCTAssertTrue(restarted, "Seq \(seq): autoReopen did not watch and restart reused ID after service restart")
                        } else {
                            let watchedNew = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                                audit.isReleased
                                    || (liveOutput.state == .deviceMissing
                                        && backend.activeDeviceListenerIDs == [reusedID])
                            }
                            if audit.isReleased { return false }
                            XCTAssertTrue(watchedNew, "Seq \(seq): reused ID was not watched after service restart")
                            if let newTok = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: true) {
                                liveOutput.setRunning(true, token: newTok)
                                audit.finishCommand(token: newTok)
                            }
                            let queuedNew = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                                audit.isReleased
                                    || (liveOutput.state == .starting
                                        && backend.activeDeviceListenerIDs == [reusedID])
                            }
                            if audit.isReleased { return false }
                            XCTAssertTrue(queuedNew, "Seq \(seq): new start on reused ID did not enter .starting")
                        }

                        // Release old installation so it finishes and cleans up ONLY its own handle.
                        listenerInstallGate.releaseAll()
                        let settledRunning = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                            audit.isReleased || liveOutput.state == .running
                        }
                        if audit.isReleased { return false }
                        XCTAssertTrue(settledRunning, "Seq \(seq): new generation on reused ID did not reach .running after old install cleanup")

                        // Kill device with ONLY deviceIsAliveChanged -> must report .deviceMissing!
                        let killStart = DispatchTime.now().uptimeNanoseconds
                        devicePresent = false
                        worldLock.withLock { valid in
                            backend.setDevices([
                                makeBlackHoleDescriptor(
                                    id: reusedID,
                                    isAlive: false,
                                    sampleRate: rate,
                                    bufferFrameSize: buf
                                )
                            ])
                            valid = false
                        }
                        let delivered = backend.emitDeviceEvent(.deviceIsAliveChanged(reusedID), deviceID: reusedID)
                        let killEnd = DispatchTime.now().uptimeNanoseconds
                        audit.recordWorldEvent(startNs: killStart, endNs: killEnd, kind: .deviceAbsent(killedID: reusedID))

                        let reportedMissing = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                            liveOutput.state == .deviceMissing || audit.isReleased
                        }
                        if audit.isReleased { return false }
                        XCTAssertEqual(delivered, 1, "Seq \(seq): expected exactly 1 active handler on reused ID after stale cleanup")
                        XCTAssertTrue(reportedMissing, "Seq \(seq): alive-only loss after stale install cleanup on reused ID did not report .deviceMissing")
                        blockedInstallRestartSameIDLosses += 1

                    case 18..<33:
                        // Stop command (async setRunning(false) or stopAndWait)
                        let useStopAndWait = rng.nextBool(percentTrue: 35)
                        let validNow = worldLock.withLock { $0 }
                        if let tok = audit.allocateAndBeginCommand(wanted: false, deviceValidNow: validNow) {
                            if useStopAndWait {
                                liveOutput.stopAndWait(token: tok)
                            } else {
                                liveOutput.setRunning(false, token: tok)
                            }
                            audit.finishCommand(token: tok)
                        }

                    case 33..<44:
                        // Concurrent race: two threads racing token t1 and token t2 (t2 > t1 MUST win)
                        let firstRunning = rng.nextBool(percentTrue: 50)
                        let secondRunning = !firstRunning
                        let validNow = worldLock.withLock { $0 }
                        if let (t1, t2) = audit.allocateAndBeginConcurrentRace(
                            firstWanted: firstRunning,
                            secondWanted: secondRunning,
                            deviceValidNow: validNow
                        ) {
                            let goA = DispatchSemaphore(value: 0)
                            let goB = DispatchSemaphore(value: 0)
                            let group = DispatchGroup()
                            let firstStopAndWait = !firstRunning && rng.nextBool(percentTrue: 40)
                            group.enter()
                            raceQueueA.async {
                                goA.wait()
                                if firstStopAndWait {
                                    liveOutput.stopAndWait(token: t1)
                                } else {
                                    liveOutput.setRunning(firstRunning, token: t1)
                                }
                                group.leave()
                            }
                            group.enter()
                            raceQueueB.async {
                                goB.wait()
                                liveOutput.setRunning(secondRunning, token: t2)
                                group.leave()
                            }
                            if rng.nextBool() {
                                goA.signal()
                                goB.signal()
                            } else {
                                goB.signal()
                                goA.signal()
                            }
                            XCTAssertEqual(group.wait(timeout: .now() + 10), .success, "Seq \(seq): concurrent race hung")
                            audit.finishConcurrentRace(t1: t1, t2: t2)
                        }

                    case 44..<58:
                        // Device loss (DeviceIsAlive, removal via deviceListChanged, or audioServiceRestarted)
                        let lossKind = rng.nextInt(upperBound: 3)
                        let startNs = DispatchTime.now().uptimeNanoseconds
                        let killedID: AudioObjectID? = devicePresent ? nextDeviceID : nil
                        if lossKind == 0 && devicePresent {
                            devicePresent = false
                            let devID = nextDeviceID
                            let rate = currentRate
                            let buf = currentBuffer
                            worldLock.withLock { valid in
                                backend.setDevices([
                                    makeBlackHoleDescriptor(
                                        id: devID,
                                        isAlive: false,
                                        sampleRate: rate,
                                        bufferFrameSize: buf
                                    )
                                ])
                                valid = false
                            }
                            backend.emitDeviceEvent(.deviceIsAliveChanged(devID), deviceID: devID)
                            let endNs = DispatchTime.now().uptimeNanoseconds
                            audit.recordWorldEvent(startNs: startNs, endNs: endNs, kind: .deviceAbsent(killedID: killedID))
                        } else if lossKind == 1 {
                            devicePresent = false
                            worldLock.withLock { valid in
                                backend.setDevices([])
                                valid = false
                            }
                            backend.emitSystemEvent(.deviceListChanged)
                            let endNs = DispatchTime.now().uptimeNanoseconds
                            audit.recordWorldEvent(startNs: startNs, endNs: endNs, kind: .deviceAbsent(killedID: killedID))
                        } else {
                            let keepAliveAfterRestart = rng.nextBool(percentTrue: 50)
                            let reuseIDAfterRestart = rng.nextBool(percentTrue: 60)
                            let replacementID: AudioObjectID?
                            if keepAliveAfterRestart {
                                let devID: AudioObjectID
                                if reuseIDAfterRestart {
                                    devID = killedID ?? nextDeviceID
                                    nextDeviceID = devID
                                } else {
                                    nextDeviceID &+= 1
                                    devID = nextDeviceID
                                }
                                if seenDeviceIDs.contains(devID) {
                                    serviceRestartReusedIDs += 1
                                }
                                seenDeviceIDs.insert(devID)
                                let rate = currentRate
                                let buf = currentBuffer
                                replacementID = devID
                                devicePresent = true
                                worldLock.withLock { valid in
                                    backend.setDevices([
                                        makeBlackHoleDescriptor(
                                            id: devID,
                                            isAlive: true,
                                            sampleRate: rate,
                                            bufferFrameSize: buf
                                        )
                                    ])
                                    valid = true
                                }
                            } else {
                                if reuseIDAfterRestart && nextDeviceID > 100 {
                                    // Reset HAL object ID allocator after service restart so subsequent
                                    // returned devices reuse prior AudioObjectIDs.
                                    nextDeviceID = 99
                                }
                                replacementID = nil
                                devicePresent = false
                                worldLock.withLock { valid in
                                    backend.setDevices([])
                                    valid = false
                                }
                            }
                            backend.emitSystemEvent(.audioServiceRestarted) {
                                audit.noteServiceRestartDelivered()
                            }
                            let endNs = DispatchTime.now().uptimeNanoseconds
                            audit.recordWorldEvent(
                                startNs: startNs,
                                endNs: endNs,
                                kind: .serviceRestarted(
                                    killedID: killedID,
                                    replacementID: replacementID,
                                    rate: replacementID != nil ? currentRate : nil,
                                    buffer: replacementID != nil ? currentBuffer : nil
                                )
                            )
                        }

                    case 58..<72:
                        // Device return (fresh ID within a service generation; may reuse prior IDs after a restart)
                        let startNs = DispatchTime.now().uptimeNanoseconds
                        let killedID: AudioObjectID? = devicePresent ? nextDeviceID : nil
                        nextDeviceID &+= 1
                        currentRate = rates[rng.nextInt(upperBound: rates.count)]
                        currentBuffer = buffers[rng.nextInt(upperBound: buffers.count)]
                        let devID = nextDeviceID
                        if seenDeviceIDs.contains(devID) {
                            serviceRestartReusedIDs += 1
                        }
                        seenDeviceIDs.insert(devID)
                        let rate = currentRate
                        let buf = currentBuffer
                        devicePresent = true
                        worldLock.withLock { valid in
                            backend.setDevices([
                                makeBlackHoleDescriptor(
                                    id: devID,
                                    isAlive: true,
                                    sampleRate: rate,
                                    bufferFrameSize: buf
                                )
                            ])
                            valid = true
                        }
                        backend.emitSystemEvent(.deviceListChanged)
                        let endNs = DispatchTime.now().uptimeNanoseconds
                        audit.recordWorldEvent(
                            startNs: startNs,
                            endNs: endNs,
                            kind: killedID != nil
                                ? .deviceReplaced(killedID: killedID, newID: devID, rate: rate, buffer: buf)
                                : .devicePresent(deviceID: devID, rate: rate, buffer: buf)
                        )

                    case 72..<84:
                        // Rate / buffer change on current device (including immediate change+restore bursts)
                        if devicePresent {
                            let prevRate = currentRate
                            let prevBuf = currentBuffer
                            let doRestoreBurst = rng.nextBool(percentTrue: 20)
                            let startNs = DispatchTime.now().uptimeNanoseconds
                            if doRestoreBurst {
                                currentRate = rates.first { $0 != prevRate } ?? 96_000
                            } else {
                                currentRate = rates[rng.nextInt(upperBound: rates.count)]
                                currentBuffer = buffers[rng.nextInt(upperBound: buffers.count)]
                            }
                            let devID = nextDeviceID
                            let rate = currentRate
                            let buf = currentBuffer
                            worldLock.withLock { valid in
                                backend.setDevices([
                                    makeBlackHoleDescriptor(
                                        id: devID,
                                        isAlive: true,
                                        sampleRate: rate,
                                        bufferFrameSize: buf
                                    )
                                ])
                                valid = true
                            }
                            if doRestoreBurst || rng.nextBool(percentTrue: 70) {
                                backend.emitDeviceEvent(.sampleRateChanged(devID), deviceID: devID)
                            } else {
                                backend.emitDeviceEvent(.bufferFrameSizeChanged(devID), deviceID: devID)
                            }
                            let endNs = DispatchTime.now().uptimeNanoseconds
                            audit.recordWorldEvent(
                                startNs: startNs,
                                endNs: endNs,
                                kind: .rateOrBufferChanged(
                                    deviceID: devID,
                                    rate: rate,
                                    buffer: buf
                                )
                            )
                            if doRestoreBurst {
                                let restoreStart = DispatchTime.now().uptimeNanoseconds
                                currentRate = prevRate
                                currentBuffer = prevBuf
                                worldLock.withLock { valid in
                                    backend.setDevices([
                                        makeBlackHoleDescriptor(
                                            id: devID,
                                            isAlive: true,
                                            sampleRate: prevRate,
                                            bufferFrameSize: prevBuf
                                        )
                                    ])
                                    valid = true
                                }
                                backend.emitDeviceEvent(.sampleRateChanged(devID), deviceID: devID)
                                let restoreEnd = DispatchTime.now().uptimeNanoseconds
                                audit.recordWorldEvent(
                                    startNs: restoreStart,
                                    endNs: restoreEnd,
                                    kind: .rateOrBufferChanged(
                                        deviceID: devID,
                                        rate: prevRate,
                                        buffer: prevBuf
                                    )
                                )
                                restoredRateChangeBursts += 1
                            }
                        }

                    case 84..<88:
                        // Random event: deviceIsAlive-only loss during acknowledged-blocked
                        // openUnit or unit.start() (half of blocked starts also queue a rate change first).
                        let blockOpen = rng.nextBool(percentTrue: 50)
                        let queueRateChange = !blockOpen && rng.nextBool(percentTrue: 50)
                        openGate.releaseAll()
                        startGate.releaseAll()
                        listenerInstallGate.releaseAll()
                        if let stopTok = audit.allocateAndBeginCommand(wanted: false, deviceValidNow: worldLock.withLock { $0 }) {
                            liveOutput.stopAndWait(token: stopTok)
                            audit.finishCommand(token: stopTok)
                        }
                        if audit.isReleased { return false }
                        XCTAssertEqual(workerGroup.wait(timeout: .now() + 10.0), .success, "Seq \(seq): worker did not settle before blocked alive-only loss")
                        if audit.isReleased { return false }

                        let killedID: AudioObjectID? = devicePresent ? nextDeviceID : nil
                        nextDeviceID &+= 1
                        let devID = nextDeviceID
                        seenDeviceIDs.insert(devID)
                        let rate = currentRate
                        let buf = currentBuffer
                        let desc = makeBlackHoleDescriptor(
                            id: devID,
                            isAlive: true,
                            sampleRate: rate,
                            bufferFrameSize: buf
                        )
                        let prepStart = DispatchTime.now().uptimeNanoseconds
                        worldLock.withLock { valid in
                            backend.setDevices([desc])
                            valid = true
                        }
                        devicePresent = true
                        backend.emitSystemEvent(.deviceListChanged)
                        let prepEnd = DispatchTime.now().uptimeNanoseconds
                        audit.recordWorldEvent(
                            startNs: prepStart,
                            endNs: prepEnd,
                            kind: killedID != nil
                                ? .deviceReplaced(killedID: killedID, newID: devID, rate: rate, buffer: buf)
                                : .devicePresent(deviceID: devID, rate: rate, buffer: buf)
                        )

                        let targetGate = blockOpen ? openGate : startGate
                        let entryAck = targetGate.armWithEntryAck()
                        if let startTok = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: true) {
                            liveOutput.setRunning(true, token: startTok)
                            audit.finishCommand(token: startTok)
                        }

                        var enteredGate = false
                        let enterDeadline = Date().addingTimeInterval(2.0)
                        while !audit.isReleased && Date() < enterDeadline {
                            if entryAck.wait(timeout: .now() + .milliseconds(2)) == .success {
                                enteredGate = true
                                break
                            }
                        }
                        if audit.isReleased { return false }
                        XCTAssertTrue(
                            enteredGate,
                            "Seq \(seq): worker did not enter blocked \(blockOpen ? "openUnit" : "unit.start()") gate for alive-only loss"
                        )

                        if queueRateChange {
                            let newRate = rates.first { $0 != currentRate } ?? 96_000
                            currentRate = newRate
                            let rcStart = DispatchTime.now().uptimeNanoseconds
                            worldLock.withLock { valid in
                                backend.setDevices([
                                    makeBlackHoleDescriptor(
                                        id: devID,
                                        isAlive: true,
                                        sampleRate: newRate,
                                        bufferFrameSize: buf
                                    )
                                ])
                                valid = true
                            }
                            backend.emitDeviceEvent(.sampleRateChanged(devID), deviceID: devID)
                            let rcEnd = DispatchTime.now().uptimeNanoseconds
                            audit.recordWorldEvent(
                                startNs: rcStart,
                                endNs: rcEnd,
                                kind: .rateOrBufferChanged(deviceID: devID, rate: newRate, buffer: buf)
                            )
                            let queued = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                                liveOutput.testingHasPendingAttempt || audit.isReleased
                            }
                            if audit.isReleased { return false }
                            XCTAssertTrue(queued, "Seq \(seq): rate change during blocked unit.start() did not queue rebuild")
                        }

                        // Emit ONLY deviceIsAliveChanged while worker is STILL blocked!
                        let lossStart = DispatchTime.now().uptimeNanoseconds
                        let aliveRate = currentRate
                        devicePresent = false
                        worldLock.withLock { valid in
                            backend.setDevices([
                                makeBlackHoleDescriptor(
                                    id: devID,
                                    isAlive: false,
                                    sampleRate: aliveRate,
                                    bufferFrameSize: buf
                                )
                            ])
                            valid = false
                        }
                        backend.emitDeviceEvent(.deviceIsAliveChanged(devID), deviceID: devID)
                        let lossEnd = DispatchTime.now().uptimeNanoseconds
                        audit.recordWorldEvent(startNs: lossStart, endNs: lossEnd, kind: .deviceAbsent(killedID: devID))

                        // Require .deviceMissing BEFORE releasing the blocked worker!
                        let reachedMissing = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                            liveOutput.state == .deviceMissing || audit.isReleased
                        }
                        XCTAssertTrue(
                            reachedMissing,
                            "Seq \(seq): deviceIsAlive-only loss during blocked \(blockOpen ? "openUnit" : "unit.start()") (queuedRate=\(queueRateChange)) did not publish .deviceMissing before worker release"
                        )
                        if blockOpen {
                            blockedOpenAliveOnlyLosses += 1
                        } else {
                            blockedStartAliveOnlyLosses += 1
                            if queueRateChange {
                                blockedStartQueuedRateAliveOnlyLosses += 1
                            }
                        }
                        if audit.isReleased { return false }
                        targetGate.releaseAll()

                    case 88..<92:
                        // Random event: A blocked in openUnit or unit.start(),
                        // replacement B appears, start is requested for B, then B dies with ONLY
                        // deviceIsAliveChanged -> .deviceMissing BEFORE A is released (optionally
                        // followed by replacement C before releasing A).
                        let blockOpen = rng.nextBool(percentTrue: 50)
                        let followWithC = rng.nextBool(percentTrue: 50)
                        openGate.releaseAll()
                        startGate.releaseAll()
                        listenerInstallGate.releaseAll()
                        if let stopTok = audit.allocateAndBeginCommand(wanted: false, deviceValidNow: worldLock.withLock { $0 }) {
                            liveOutput.stopAndWait(token: stopTok)
                            audit.finishCommand(token: stopTok)
                        }
                        if audit.isReleased { return false }
                        XCTAssertEqual(workerGroup.wait(timeout: .now() + 10.0), .success, "Seq \(seq): worker did not settle before A->B->dead event")
                        if audit.isReleased { return false }

                        let killedBeforeA: AudioObjectID? = devicePresent ? nextDeviceID : nil
                        nextDeviceID &+= 1
                        let devA = nextDeviceID
                        seenDeviceIDs.insert(devA)
                        let rateA = currentRate
                        let bufA = currentBuffer
                        let prepStart = DispatchTime.now().uptimeNanoseconds
                        worldLock.withLock { valid in
                            backend.setDevices([
                                makeBlackHoleDescriptor(
                                    id: devA,
                                    isAlive: true,
                                    sampleRate: rateA,
                                    bufferFrameSize: bufA
                                )
                            ])
                            valid = true
                        }
                        devicePresent = true
                        backend.emitSystemEvent(.deviceListChanged)
                        let prepEnd = DispatchTime.now().uptimeNanoseconds
                        audit.recordWorldEvent(
                            startNs: prepStart,
                            endNs: prepEnd,
                            kind: killedBeforeA != nil
                                ? .deviceReplaced(killedID: killedBeforeA, newID: devA, rate: rateA, buffer: bufA)
                                : .devicePresent(deviceID: devA, rate: rateA, buffer: bufA)
                        )

                        let targetGate = blockOpen ? openGate : startGate
                        let entryAck = targetGate.armWithEntryAck()
                        let startTokA = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: true)
                        if let startTokA {
                            liveOutput.setRunning(true, token: startTokA)
                            audit.finishCommand(token: startTokA)
                        }

                        var enteredGate = false
                        let enterDeadline = Date().addingTimeInterval(2.0)
                        while !audit.isReleased && Date() < enterDeadline {
                            if entryAck.wait(timeout: .now() + .milliseconds(2)) == .success {
                                enteredGate = true
                                break
                            }
                        }
                        if audit.isReleased { return false }
                        XCTAssertTrue(
                            enteredGate,
                            "Seq \(seq): worker A did not enter blocked \(blockOpen ? "openUnit" : "unit.start()") gate for A->B->dead"
                        )

                        // Replace A with B while A is STILL blocked!
                        nextDeviceID &+= 1
                        let devB = nextDeviceID
                        let rateB = rates[rng.nextInt(upperBound: rates.count)]
                        let bufB = buffers[rng.nextInt(upperBound: buffers.count)]
                        currentRate = rateB
                        currentBuffer = bufB
                        let replaceStart = DispatchTime.now().uptimeNanoseconds
                        worldLock.withLock { valid in
                            backend.setDevices([
                                makeBlackHoleDescriptor(
                                    id: devB,
                                    isAlive: true,
                                    sampleRate: rateB,
                                    bufferFrameSize: bufB
                                )
                            ])
                            valid = true
                        }
                        devicePresent = true
                        backend.emitSystemEvent(.deviceListChanged)
                        let replaceEnd = DispatchTime.now().uptimeNanoseconds
                        audit.recordWorldEvent(
                            startNs: replaceStart,
                            endNs: replaceEnd,
                            kind: .deviceReplaced(killedID: devA, newID: devB, rate: rateB, buffer: bufB)
                        )

                        if autoReopen {
                            let autoRestarted = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                                audit.isReleased
                                    || (liveOutput.state == .starting
                                        && audit.lastToken > (startTokA ?? 0)
                                        && backend.activeDeviceListenerIDs == [devB])
                            }
                            if audit.isReleased { return false }
                            XCTAssertTrue(autoRestarted, "Seq \(seq): autoReopen did not queue start on watched replacement B while A blocked")
                        } else {
                            let sawMissingWithBWatched = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                                audit.isReleased
                                    || (liveOutput.state == .deviceMissing
                                        && backend.activeDeviceListenerIDs == [devB])
                            }
                            if audit.isReleased { return false }
                            XCTAssertTrue(sawMissingWithBWatched, "Seq \(seq): B replacement did not publish .deviceMissing and watch B while A blocked")
                            if let tokB = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: true) {
                                liveOutput.setRunning(true, token: tokB)
                                audit.finishCommand(token: tokB)
                            }
                            let queuedB = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                                audit.isReleased
                                    || (liveOutput.state == .starting
                                        && liveOutput.testingHasPendingAttempt
                                        && backend.activeDeviceListenerIDs == [devB])
                            }
                            if audit.isReleased { return false }
                            XCTAssertTrue(queuedB, "Seq \(seq): start request for B did not queue behind blocked A with B watched")
                        }

                        // Kill B with ONLY deviceIsAliveChanged(devB) BEFORE releasing A!
                        let killBStart = DispatchTime.now().uptimeNanoseconds
                        devicePresent = false
                        worldLock.withLock { valid in
                            backend.setDevices([
                                makeBlackHoleDescriptor(
                                    id: devB,
                                    isAlive: false,
                                    sampleRate: rateB,
                                    bufferFrameSize: bufB
                                )
                            ])
                            valid = false
                        }
                        backend.emitDeviceEvent(.deviceIsAliveChanged(devB), deviceID: devB)
                        let killBEnd = DispatchTime.now().uptimeNanoseconds
                        audit.recordWorldEvent(
                            startNs: killBStart,
                            endNs: killBEnd,
                            kind: .deviceAbsent(killedID: devB)
                        )

                        let sawBMissingBeforeRelease = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                            liveOutput.state == .deviceMissing || audit.isReleased
                        }
                        if audit.isReleased { return false }
                        XCTAssertTrue(
                            sawBMissingBeforeRelease,
                            "Seq \(seq): A->B->B-dead (alive-only) while A blocked in \(blockOpen ? "openUnit" : "unit.start()") did not publish .deviceMissing BEFORE releasing A"
                        )
                        if blockOpen {
                            blockedOpenABDeadLosses += 1
                        } else {
                            blockedStartABDeadLosses += 1
                        }

                        if followWithC {
                            nextDeviceID &+= 1
                            let devC = nextDeviceID
                            let rateC = rates[rng.nextInt(upperBound: rates.count)]
                            let bufC = buffers[rng.nextInt(upperBound: buffers.count)]
                            currentRate = rateC
                            currentBuffer = bufC
                            let cStart = DispatchTime.now().uptimeNanoseconds
                            worldLock.withLock { valid in
                                backend.setDevices([
                                    makeBlackHoleDescriptor(
                                        id: devC,
                                        isAlive: true,
                                        sampleRate: rateC,
                                        bufferFrameSize: bufC
                                    )
                                ])
                                valid = true
                            }
                            devicePresent = true
                            backend.emitSystemEvent(.deviceListChanged)
                            let cEnd = DispatchTime.now().uptimeNanoseconds
                            audit.recordWorldEvent(
                                startNs: cStart,
                                endNs: cEnd,
                                kind: .devicePresent(deviceID: devC, rate: rateC, buffer: bufC)
                            )
                            if !autoReopen {
                                _ = waitUntil(timeout: 10.0, pollIntervalMs: 1) {
                                    audit.isReleased || backend.activeDeviceListenerIDs == [devC]
                                }
                                if audit.isReleased { return false }
                                if let tokC = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: true) {
                                    liveOutput.setRunning(true, token: tokC)
                                    audit.finishCommand(token: tokC)
                                }
                            }
                        }

                        targetGate.releaseAll()

                    case 92..<95:
                        openGate.armOpportunistic()

                    case 95..<98:
                        startGate.armOpportunistic()

                    default:
                        openGate.releaseAll()
                        startGate.releaseAll()
                        listenerInstallGate.releaseAll()
                    }
                    return true
                }()
                if !stillOwned {
                    break
                }

                // Small random spacing between operations (0..2 ms) to hit diverse interleavings.
                let delayUs = UInt32(rng.nextInt(upperBound: 2_000))
                if delayUs > 0 {
                    usleep(delayUs)
                }
            }

            // For `.inStopAndWaitWillStop`, ensure output reaches `.running` and then release owner
            // inside `.willStop` WHILE `stopAndWait` is actively in flight on the main thread!
            if releaseMode == .inStopAndWaitWillStop,
               let liveOutput = ownerLock.withLock({ $0.output }) {
                openGate.releaseAll()
                startGate.releaseAll()
                listenerInstallGate.releaseAll()
                if !devicePresent {
                    nextDeviceID &+= 1
                    let desc = makeBlackHoleDescriptor(
                        id: nextDeviceID,
                        isAlive: true,
                        sampleRate: currentRate,
                        bufferFrameSize: currentBuffer
                    )
                    let mutStart = DispatchTime.now().uptimeNanoseconds
                    worldLock.withLock { valid in
                        backend.setDevices([desc])
                        valid = true
                    }
                    devicePresent = true
                    backend.emitSystemEvent(.deviceListChanged)
                    let mutEnd = DispatchTime.now().uptimeNanoseconds
                    audit.recordWorldEvent(
                        startNs: mutStart,
                        endNs: mutEnd,
                        kind: .devicePresent(deviceID: nextDeviceID, rate: currentRate, buffer: currentBuffer)
                    )
                }
                if !audit.lastWanted || liveOutput.state != .running {
                    if let startTok = audit.allocateAndBeginCommand(wanted: true, deviceValidNow: true) {
                        liveOutput.setRunning(true, token: startTok)
                        audit.finishCommand(token: startTok)
                    }
                }
                _ = waitUntil(timeout: 10.0, pollIntervalMs: 2) { liveOutput.state == .running }
                if liveOutput.state == .running {
                    armStopWillStopRelease.withLock { $0 = true }
                    if let stopTok = audit.allocateAndBeginCommand(wanted: false, deviceValidNow: true) {
                        liveOutput.stopAndWait(token: stopTok)
                        audit.finishCommand(token: stopTok)
                    }
                }
            }

            // If a callback-based release mode never triggered during the steps, release directly now.
            if releaseMode != .none && !audit.isReleased {
                _ = releaseOwnerIfNeeded()
            }

            let wasReleased = audit.isReleased
            if wasReleased {
                ownerReleaseCount += 1
                if audit.releaseHadCommandInFlight {
                    inFlightCommandReleaseCount += 1
                }
                // Teardown invariant: Require actual teardown-completion signal BEFORE releasing open/start gates!
                XCTAssertEqual(
                    deinitCompletedSem.wait(timeout: .now() + 10.0),
                    .success,
                    "Seq \(seq): BlackHoleOutput.deinit teardown did not complete promptly after owner release (mode=\(releaseMode))"
                )
                XCTAssertNil(ownerLock.withLock { $0.weakOutput }, "Seq \(seq): weak reference remained non-nil after deinit completed")
            }

            // Unblock all open/start/listener gates so any blocked workers can finish and dispose cleanly.
            openGate.releaseAll()
            startGate.releaseAll()
            listenerInstallGate.releaseAll()

            blockedOpenTotal += openGate.blockCount
            blockedStartTotal += startGate.blockCount

            if wasReleased {
                // Teardown invariant: Await full worker completion BEFORE checking units and listeners (no polling mask!).
                XCTAssertEqual(
                    workerGroup.wait(timeout: .now() + 10.0),
                    .success,
                    "Seq \(seq): released worker did not complete disposal"
                )
                XCTAssertTrue(
                    backend.openedUnits.allSatisfy { !$0.isStarted },
                    "Seq \(seq): started unit survived owner destruction"
                )
                XCTAssertTrue(
                    backend.openedUnits.allSatisfy { $0.stopAndDisposeCallCount >= 1 },
                    "Seq \(seq): opened unit was never disposed after owner destruction"
                )
                XCTAssertFalse(
                    backend.hasActiveSystemListeners,
                    "Seq \(seq): system HAL listeners survived owner destruction"
                )
                XCTAssertEqual(
                    backend.activeDeviceListenerRegistrationCount,
                    0,
                    "Seq \(seq): device HAL listener registrations survived owner destruction"
                )
                XCTAssertTrue(
                    backend.activeDeviceListenerIDs.isEmpty,
                    "Seq \(seq): device HAL listeners survived owner destruction"
                )
                XCTAssertTrue(
                    backend.duplicateDeviceListenerRemovalHandles.isEmpty,
                    "Seq \(seq): duplicate device listener handle removal detected: \(backend.duplicateDeviceListenerRemovalHandles)"
                )
                XCTAssertTrue(
                    backend.duplicateDeviceListenerRemovalIDs.isEmpty,
                    "Seq \(seq): duplicate device listener removal detected: \(backend.duplicateDeviceListenerRemovalIDs)"
                )
                XCTAssertTrue(
                    backend.duplicateDeviceListenerInstallIDs.isEmpty,
                    "Seq \(seq): duplicate device listener install detected: \(backend.duplicateDeviceListenerInstallIDs)"
                )
                XCTAssertEqual(
                    backend.deviceListenerInstallCount,
                    backend.deviceListenerRemoveCount,
                    "Seq \(seq): device listener install/remove count mismatch (\(backend.deviceListenerInstallCount) vs \(backend.deviceListenerRemoveCount))"
                )

                // invariant & Truthful-state invariant: Validate released sequences through the release boundary too!
                audit.validateLastAcceptedCommandWins(seq: seq, wasReleased: true, finalOutputState: nil)
                audit.validateTruthfulStateReports(
                    seq: seq,
                    wasReleased: true,
                    autoReopen: autoReopen,
                    backend: backend,
                    output: nil
                )

                // Device-watch invariant: Gap measured strictly up to the exact release boundary (including release tail!).
                let pullStats = pullMonitor.markDetachedAndFinalize()
                if pullStats.maxGapMs > globalMaxPullGapMs {
                    globalMaxPullGapMs = pullStats.maxGapMs
                }
                let pullGapLimitMs = isCIEnvironment ? 1_000.0 : 100.0
                XCTAssertLessThanOrEqual(
                    pullStats.maxGapMs,
                    pullGapLimitMs,
                    "Seq \(seq): pull gap \(String(format: "%.2f", pullStats.maxGapMs)) ms exceeded \(pullGapLimitMs) ms through owner release"
                )
            } else if let output = ownerLock.withLock({ $0.output }) {
                // Wait for the state machine, any unblocked background worker, and callback queue
                // to settle completely on the last accepted command.
                let settled = waitUntil(timeout: 10.0, pollIntervalMs: 2) {
                    if !output.testingIsQuiescent {
                        return false
                    }
                    let lastTok = audit.lastToken
                    let lastWanted = audit.lastWanted
                    let currentState = output.state
                    guard let lastObs = audit.observations.last,
                          lastObs.token == lastTok,
                          lastObs.state == currentState else {
                        return false
                    }
                    if !lastWanted {
                        return currentState == .stopped && backend.openedUnits.allSatisfy { !$0.isStarted }
                    }
                    switch currentState {
                    case .running:
                        guard let live = backend.currentDevices().first(where: { $0.uid == BlackHoleOutput.requiredDeviceUID }),
                              live.isAlive else {
                            return false
                        }
                        let running = backend.openedUnits.filter { $0.isStarted }
                        return running.count == 1
                            && running[0].deviceID == live.deviceID
                            && running[0].deviceSampleRate == live.sampleRate
                            && running[0].deviceBufferFrames == live.bufferFrameSize
                            && output.metricsSnapshot().boundDeviceID == live.deviceID
                            && output.metricsSnapshot().deviceSampleRate == live.sampleRate
                            && mic_output_rt_is_render_enabled(output.testingRTState)
                    case .deviceMissing:
                        if autoReopen,
                           let live = backend.currentDevices().first(where: { $0.uid == BlackHoleOutput.requiredDeviceUID }),
                           live.isAlive {
                            return false
                        }
                        return backend.openedUnits.allSatisfy { !$0.isStarted }
                            && !mic_output_rt_is_render_enabled(output.testingRTState)
                    case .starting, .stopped, .failed:
                        return false
                    }
                }

                XCTAssertTrue(
                    settled,
                    "Seq \(seq) (seed=\(seed), autoReopen=\(autoReopen)) failed to settle truthfully: lastToken=\(audit.lastToken) lastWanted=\(audit.lastWanted) state=\(output.state) lastObs=\(String(describing: audit.observations.last)) liveDesc=\(String(describing: backend.currentDevices().first)) runningUnits=\(backend.openedUnits.filter { $0.isStarted }.count) renderEnabled=\(mic_output_rt_is_render_enabled(output.testingRTState))"
                )

                // invariant & Truthful-state invariant: Validate full command history & every state transition against independent audit log.
                audit.validateLastAcceptedCommandWins(seq: seq, wasReleased: false, finalOutputState: output.state)
                audit.validateTruthfulStateReports(
                    seq: seq,
                    wasReleased: false,
                    autoReopen: autoReopen,
                    backend: backend,
                    output: output
                )

                // Device-watch invariant: Finalize pull continuity right before detaching pull.
                let pullStats = pullMonitor.markDetachedAndFinalize()
                if pullStats.maxGapMs > globalMaxPullGapMs {
                    globalMaxPullGapMs = pullStats.maxGapMs
                }
                let pullGapLimitMs = isCIEnvironment ? 1_000.0 : 100.0
                XCTAssertLessThanOrEqual(
                    pullStats.maxGapMs,
                    pullGapLimitMs,
                    "Seq \(seq): pull stalled for \(String(format: "%.2f", pullStats.maxGapMs)) ms (> \(pullGapLimitMs) ms)"
                )

                // Clean teardown of non-released sequence.
                output.replacePull(nil)
                if let stopTok = audit.allocateAndBeginCommand(wanted: false, deviceValidNow: worldLock.withLock { $0 }) {
                    output.stopAndWait(token: stopTok)
                    audit.finishCommand(token: stopTok)
                }
                XCTAssertEqual(workerGroup.wait(timeout: .now() + 10.0), .success)
                XCTAssertEqual(output.state, .stopped)
                XCTAssertTrue(backend.openedUnits.allSatisfy { !$0.isStarted })
                XCTAssertFalse(backend.hasActiveSystemListeners)
                XCTAssertEqual(
                    backend.activeDeviceListenerRegistrationCount,
                    0,
                    "Seq \(seq): device HAL listener registrations survived stop"
                )
                XCTAssertTrue(backend.activeDeviceListenerIDs.isEmpty)
                XCTAssertTrue(
                    backend.duplicateDeviceListenerRemovalHandles.isEmpty,
                    "Seq \(seq): duplicate device listener handle removal detected: \(backend.duplicateDeviceListenerRemovalHandles)"
                )
                XCTAssertTrue(
                    backend.duplicateDeviceListenerRemovalIDs.isEmpty,
                    "Seq \(seq): duplicate device listener removal detected: \(backend.duplicateDeviceListenerRemovalIDs)"
                )
                XCTAssertTrue(
                    backend.duplicateDeviceListenerInstallIDs.isEmpty,
                    "Seq \(seq): duplicate device listener install detected: \(backend.duplicateDeviceListenerInstallIDs)"
                )
                XCTAssertEqual(
                    backend.deviceListenerInstallCount,
                    backend.deviceListenerRemoveCount,
                    "Seq \(seq): device listener install/remove count mismatch (\(backend.deviceListenerInstallCount) vs \(backend.deviceListenerRemoveCount))"
                )
                XCTAssertFalse(streamBalanceLock.withLock { $0.active }, "Seq \(seq): unbalanced stream event left active after stop")
            }

            if !wasReleased {
                // Local `output` binding from `else if let output` is now out of scope:
                // drop the owner's sole remaining reference inside an inner scope so `-Onone`
                // releases it immediately before waiting on `deinitCompletedSem`.
                do {
                    let dropped = ownerLock.withLock { box -> BlackHoleOutput? in
                        let existing = box.output
                        box.output = nil
                        return existing
                    }
                    _ = dropped
                }
                XCTAssertEqual(
                    deinitCompletedSem.wait(timeout: .now() + 10.0),
                    .success,
                    "Seq \(seq): surviving sequence deinit did not complete"
                )
                audit.validateDeinitBoundaryAfterSurvivingSequence(seq: seq)
            }

            XCTAssertNil(
                streamBalanceLock.withLock { $0.violation },
                "Seq \(seq): stream event balance violation: \(streamBalanceLock.withLock { $0.violation ?? "" })"
            )
            XCTAssertLessThanOrEqual(
                backend.maxConcurrentOpenUnitCalls,
                1,
                "Seq \(seq): overlapping openUnit calls detected"
            )
            XCTAssertLessThanOrEqual(
                audit.maxConcurrentWorkers,
                1,
                "Seq \(seq): overlapping openQueue workers detected"
            )
        }

        // Dedicated verification of invariant across all 4 owner-destruction modes
        // with acknowledged gate entry, teardown-completion signal, and awaited worker exit.
        for i in 0..<80 {
            let mode: OwnerReleaseMode
            switch i % 4 {
            case 0: mode = .inStreamEvent
            case 1: mode = .inOnState
            case 2: mode = .directMidFlight // while openUnit blocked
            default: mode = .directMidFlight // while unit.start() blocked
            }
            verifyOwnerDeinitCompletesCleanly(iteration: i, mode: mode)
        }

        print(
            String(
                format: "[stress] sequences=%d seed=0x%llx ownerReleases=%d inFlightCommandReleases=%d blockedOpens=%d blockedStarts=%d blockedOpenAliveOnlyLosses=%d blockedStartAliveOnlyLosses=%d blockedStartQueuedRateAliveOnlyLosses=%d blockedOpenABDeadLosses=%d blockedStartABDeadLosses=%d serviceRestartReusedIDs=%d blockedInstallRestartSameIDLosses=%d restoredRateChangeBursts=%d verifiedLongOpenBlocks=%d verifiedLongStartBlocks=%d minLongHoldMs=%.2f willStartLossChecks=%d maxPullGapMs=%.2f",
                totalSequences,
                seed,
                ownerReleaseCount,
                inFlightCommandReleaseCount,
                blockedOpenTotal,
                blockedStartTotal,
                blockedOpenAliveOnlyLosses,
                blockedStartAliveOnlyLosses,
                blockedStartQueuedRateAliveOnlyLosses,
                blockedOpenABDeadLosses,
                blockedStartABDeadLosses,
                serviceRestartReusedIDs,
                blockedInstallRestartSameIDLosses,
                restoredRateChangeBursts,
                verifiedLongOpenBlocks,
                verifiedLongStartBlocks,
                minMeasuredLongBlockHoldMs,
                willStartLossChecks,
                globalMaxPullGapMs
            )
        )

        XCTAssertGreaterThan(ownerReleaseCount, 100)
        XCTAssertGreaterThan(inFlightCommandReleaseCount, 20)
        XCTAssertGreaterThan(blockedOpenTotal, 0)
        XCTAssertGreaterThan(blockedStartTotal, 0)
        XCTAssertGreaterThanOrEqual(blockedOpenAliveOnlyLosses, 20)
        XCTAssertGreaterThanOrEqual(blockedStartAliveOnlyLosses, 20)
        XCTAssertGreaterThanOrEqual(blockedStartQueuedRateAliveOnlyLosses, 10)
        XCTAssertGreaterThanOrEqual(blockedOpenABDeadLosses, 20)
        XCTAssertGreaterThanOrEqual(blockedStartABDeadLosses, 20)
        XCTAssertGreaterThanOrEqual(serviceRestartReusedIDs, 50)
        XCTAssertGreaterThanOrEqual(blockedInstallRestartSameIDLosses, 20)
        XCTAssertGreaterThanOrEqual(restoredRateChangeBursts, 20)
        XCTAssertGreaterThanOrEqual(verifiedLongOpenBlocks, 10)
        XCTAssertGreaterThanOrEqual(verifiedLongStartBlocks, 10)
        XCTAssertGreaterThanOrEqual(minMeasuredLongBlockHoldMs, 110.0)
        XCTAssertGreaterThanOrEqual(willStartLossChecks, 10)
        let globalPullGapLimitMs = isCIEnvironment ? 1_000.0 : 100.0
        XCTAssertLessThanOrEqual(
            globalMaxPullGapMs,
            globalPullGapLimitMs,
            "Global max pull gap \(String(format: "%.2f", globalMaxPullGapMs)) ms exceeded \(globalPullGapLimitMs) ms"
        )
    }

    private func verifyOwnerDeinitCompletesCleanly(iteration: Int, mode: OwnerReleaseMode) {
        let backend = FakeOutputBackend()
        backend.setDriveRenderCallbacks(true)
        backend.setDevices([makeBlackHoleDescriptor(id: 100)])

        let openGate = BlockGate()
        let startGate = BlockGate()
        var gateEntryAck: DispatchSemaphore? = nil
        let callbackTriggeredRelease = DispatchSemaphore(value: 0)
        let deinitCompletedSem = DispatchSemaphore(value: 0)
        let workerGroup = DispatchGroup()
        let pullMonitor = PullContinuityMonitor()

        if mode == .directMidFlight && iteration % 4 == 2 {
            gateEntryAck = openGate.armWithEntryAck()
            backend.setOpenHook { _ in
                openGate.waitIfArmed()
            }
        } else if mode == .directMidFlight && iteration % 4 == 3 {
            gateEntryAck = startGate.armWithEntryAck()
            backend.setStartHook { _ in
                startGate.waitIfArmed()
            }
        }

        let ownerLock = OSAllocatedUnfairLock<OwnerBox>(initialState: OwnerBox())

        do {
            let output = BlackHoleOutput(backend: backend, drainIntervalMs: 10)
            ownerLock.withLock { box in
                box.output = output
                box.weakOutput = output
            }

            output.testingOnDeinitCompleted = {
                deinitCompletedSem.signal()
            }
            output.testingOnWorkerBegin = { _ in
                workerGroup.enter()
            }
            output.testingOnWorkerEnd = { _ in
                workerGroup.leave()
            }

            if mode == .inStreamEvent {
                output.onStreamEvent = { event in
                    if case .willStart(_, let onDevice) = event, onDevice {
                        _ = pullMonitor.markDetachedAndFinalize()
                        let dropped = ownerLock.withLock { box -> BlackHoleOutput? in
                            let existing = box.output
                            box.output = nil
                            return existing
                        }
                        callbackTriggeredRelease.signal()
                        _ = dropped
                    }
                }
            } else if mode == .inOnState {
                output.onState = { _, state in
                    if state == .running {
                        _ = pullMonitor.markDetachedAndFinalize()
                        let dropped = ownerLock.withLock { box -> BlackHoleOutput? in
                            let existing = box.output
                            box.output = nil
                            return existing
                        }
                        callbackTriggeredRelease.signal()
                        _ = dropped
                    }
                }
            }

            pullMonitor.markAttached()
            output.replacePull { _, _, _ in
                pullMonitor.recordPull()
            }
            output.setRunning(true, token: 1)

            if mode == .directMidFlight {
                // Teardown invariant: Assert acknowledged gate entry before releasing owner!
                XCTAssertEqual(
                    gateEntryAck?.wait(timeout: .now() + 10.0),
                    .success,
                    "Blocked worker never entered gate (iteration \(iteration))"
                )
                _ = pullMonitor.markDetachedAndFinalize()
                let dropped = ownerLock.withLock { box -> BlackHoleOutput? in
                    let existing = box.output
                    box.output = nil
                    return existing
                }
                _ = dropped
            }
        }

        if mode == .directMidFlight {
            // Even while blocked in openUnit/unit.start(), deinit teardown MUST complete BEFORE releasing the gate!
            XCTAssertEqual(
                deinitCompletedSem.wait(timeout: .now() + 10.0),
                .success,
                "Owner deinit teardown hung during blocked open/start (iteration \(iteration))"
            )
            XCTAssertNil(ownerLock.withLock { $0.weakOutput })
            openGate.releaseAll()
            startGate.releaseAll()
        } else {
            XCTAssertEqual(
                callbackTriggeredRelease.wait(timeout: .now() + 10.0),
                .success,
                "Expected callback release mode \(mode) did not trigger (iteration \(iteration))"
            )
            XCTAssertEqual(
                deinitCompletedSem.wait(timeout: .now() + 10.0),
                .success,
                "Owner deinit teardown did not complete in callback mode \(mode) (iteration \(iteration))"
            )
            XCTAssertNil(ownerLock.withLock { $0.weakOutput })
        }

        // Teardown invariant: Await worker completion BEFORE checking units and listeners (no polling mask!).
        XCTAssertEqual(
            workerGroup.wait(timeout: .now() + 10.0),
            .success,
            "Released worker did not complete disposal (iteration \(iteration))"
        )
        XCTAssertTrue(
            backend.openedUnits.allSatisfy { !$0.isStarted },
            "Started unit survived owner deinit (iteration \(iteration))"
        )
        XCTAssertTrue(
            backend.openedUnits.allSatisfy { $0.stopAndDisposeCallCount >= 1 },
            "Opened unit was not disposed on owner deinit (iteration \(iteration))"
        )
        XCTAssertFalse(
            backend.hasActiveSystemListeners,
            "System HAL listeners survived owner deinit (iteration \(iteration))"
        )
        XCTAssertEqual(
            backend.activeDeviceListenerRegistrationCount,
            0,
            "Device HAL listener registrations survived owner deinit (iteration \(iteration))"
        )
        XCTAssertTrue(
            backend.activeDeviceListenerIDs.isEmpty,
            "Device HAL listeners survived owner deinit (iteration \(iteration))"
        )
        XCTAssertTrue(
            backend.duplicateDeviceListenerRemovalHandles.isEmpty,
            "Duplicate device listener handle removal detected on owner deinit (iteration \(iteration)): \(backend.duplicateDeviceListenerRemovalHandles)"
        )
        XCTAssertTrue(
            backend.duplicateDeviceListenerRemovalIDs.isEmpty,
            "Duplicate device listener removal detected on owner deinit (iteration \(iteration)): \(backend.duplicateDeviceListenerRemovalIDs)"
        )
        XCTAssertTrue(
            backend.duplicateDeviceListenerInstallIDs.isEmpty,
            "Duplicate device listener install detected on owner deinit (iteration \(iteration)): \(backend.duplicateDeviceListenerInstallIDs)"
        )
        XCTAssertEqual(
            backend.deviceListenerInstallCount,
            backend.deviceListenerRemoveCount,
            "Device listener install/remove mismatch on owner deinit (iteration \(iteration))"
        )

        let pullStats = pullMonitor.markDetachedAndFinalize()
        let pullGapLimitMs = isCIEnvironment ? 1_000.0 : 100.0
        XCTAssertLessThanOrEqual(
            pullStats.maxGapMs,
            pullGapLimitMs,
            "Pull gap \(pullStats.maxGapMs) ms exceeded \(pullGapLimitMs) ms before owner release (iteration \(iteration))"
        )
    }
}
