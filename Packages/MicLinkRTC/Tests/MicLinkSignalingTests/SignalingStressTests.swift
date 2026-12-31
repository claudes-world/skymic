// SPDX-License-Identifier: MIT

import Foundation
import MicLinkCore
import os
import XCTest
@testable import MicLinkSignaling

/// 20,000-interleaving deterministic concurrency and suspension-point stress suite exercising
/// `SignalingListener`, `CoreServerSignalingCodec`, `CoreCredentialExecutor`, `PairingInitiator`,
/// and `SessionInitiator` across connect, pair steps, offers, answers/rejects, disconnects,
/// evictions, revocations, credential replacement, reconcile, stop, and restart.
final class SignalingStressTests: XCTestCase {
    private static let totalInterleavings = 20_000
    private static let shardCount = 4
    private static let baseSeed: UInt64 = 0x516A_1106_2026_0001
    private static let defaultWatchdogSeconds: Double = 30.0

    private static let serverIP = "100.64.0.1"
    private static let peerIPs = ["100.64.0.20", "100.64.0.21", "100.64.0.22"]
    private static let serverIndex: UInt32 = 11
    private static let clientIndex: UInt32 = 12
    private static let basePort: UInt16 = 47_611

    private static let idR = DeviceID(bytes: Array(0x50...0x5F))!
    private static let deviceIDs: [DeviceID] = [
        DeviceID(bytes: Array(0x40...0x4F))!,
        DeviceID(bytes: Array(0x60...0x6F))!,
    ]

    private struct StressRunConfiguration: Sendable {
        let baseSeed: UInt64
        let totalCount: Int
        let startIndex: Int
        let shardCount: Int
        let watchdogSeconds: Double
        let varyTaskPriorities: Bool

        static func fromEnvironment() -> StressRunConfiguration {
            let env = ProcessInfo.processInfo.environment
            let seed: UInt64
            if let raw = env["MICLINK_STRESS_SEED"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty
            {
                if raw.lowercased() == "random" {
                    seed = UInt64.random(in: 1...UInt64.max)
                } else if raw.lowercased().hasPrefix("0x"),
                          let parsed = UInt64(raw.dropFirst(2), radix: 16)
                {
                    seed = parsed
                } else if let parsed = UInt64(raw) {
                    seed = parsed
                } else {
                    seed = SignalingStressTests.baseSeed
                }
            } else {
                seed = SignalingStressTests.baseSeed
            }

            let count = max(1, Int(env["MICLINK_STRESS_COUNT"] ?? "") ?? SignalingStressTests.totalInterleavings)
            let startIdx = max(0, Int(env["MICLINK_STRESS_START_INDEX"] ?? "") ?? 0)
            let shards = max(1, min(count, Int(env["MICLINK_STRESS_SHARDS"] ?? "") ?? SignalingStressTests.shardCount))
            let watchdog = max(0.1, Double(env["MICLINK_STRESS_WATCHDOG_SECONDS"] ?? "") ?? SignalingStressTests.defaultWatchdogSeconds)
            let varyPriority: Bool
            if let raw = env["MICLINK_STRESS_VARY_PRIORITY"]?.lowercased() {
                varyPriority = (raw == "1" || raw == "true" || raw == "yes")
            } else {
                varyPriority = false
            }
            return StressRunConfiguration(
                baseSeed: seed,
                totalCount: count,
                startIndex: startIdx,
                shardCount: shards,
                watchdogSeconds: watchdog,
                varyTaskPriorities: varyPriority
            )
        }

        var seedHex: String {
            String(format: "0x%016llx", baseSeed)
        }

        func priority(for shard: Int) -> TaskPriority? {
            guard varyTaskPriorities else { return nil }
            let table: [TaskPriority] = [.high, .medium, .low, .utility]
            return table[shard % table.count]
        }

        func innerPriority(for step: Int) -> TaskPriority? {
            guard varyTaskPriorities else { return nil }
            let table: [TaskPriority] = [.utility, .high, .low, .medium]
            return table[step % table.count]
        }
    }

    func testTwentyThousandRandomInterleavingsHoldAllSignalingInvariants() async throws {
        let config = StressRunConfiguration.fromEnvironment()
        let runStartNs = DispatchTime.now().uptimeNanoseconds
        print(
            "STRESS_SIGNALING_START seed=\(config.seedHex) count=\(config.totalCount) "
                + "startIndex=\(config.startIndex) shards=\(config.shardCount) "
                + "watchdogSec=\(String(format: "%.2f", config.watchdogSeconds)) "
                + "varyPriority=\(config.varyTaskPriorities)"
        )
        fflush(stdout)

        let coordinator = StressWatchdogCoordinator(
            baseSeed: config.baseSeed,
            shardCount: config.shardCount,
            watchdogTimeoutNs: UInt64(config.watchdogSeconds * 1_000_000_000.0)
        )
        let failures = OSAllocatedUnfairLock(initialState: [String]())
        let completedCount = OSAllocatedUnfairLock(initialState: 0)
        let scenarioCounts = OSAllocatedUnfairLock(initialState: [Int](repeating: 0, count: 9))

        let basePerShard = config.totalCount / config.shardCount
        let remainder = config.totalCount % config.shardCount

        var nextStart = config.startIndex
        var mutableShardRanges: [(shard: Int, range: Range<Int>)] = []
        for shard in 0..<config.shardCount {
            let shardLen = basePerShard + (shard < remainder ? 1 : 0)
            mutableShardRanges.append((shard, nextStart..<(nextStart + shardLen)))
            nextStart += shardLen
        }
        let shardRanges = mutableShardRanges

        let outcome = await coordinator.run { coord in
            for entry in shardRanges {
                let shard = entry.shard
                let range = entry.range
                let priority = config.priority(for: shard)
                let task = Task(priority: priority) {
                    defer { coord.markShardFinished(shard) }
                    for iter in range {
                        if coord.shouldStop || !failures.withLock({ $0.isEmpty }) {
                            return
                        }
                        let seqSeed = config.baseSeed ^ (UInt64(iter) &* 0x9E37_79B9_7F4A_7C15)
                        let diag = StressSequenceDiagnostics(
                            shard: shard,
                            baseSeed: config.baseSeed,
                            sequenceIndex: iter,
                            sequenceSeed: seqSeed
                        )
                        coord.beginSequence(shard: shard, diagnostics: diag)
                        let outcome = await Self.runSingleInterleaving(
                            index: iter,
                            baseSeed: config.baseSeed,
                            config: config,
                            diag: diag
                        )
                        if let failure = outcome.failure {
                            if coord.shouldStop || Task.isCancelled {
                                return
                            }
                            let report = "Interleaving #\(iter) (seed=\(config.seedHex), seqSeed=\(String(format: "0x%016llx", seqSeed))) failed: \(failure)\n\(diag.dump(nowNs: DispatchTime.now().uptimeNanoseconds))"
                            failures.withLock { list in
                                if list.count < 5 {
                                    list.append(report)
                                }
                            }
                            coord.signalFailure(report)
                            return
                        }
                        if let exercised = outcome.exercisedScenario, exercised >= 0 && exercised < 9 {
                            scenarioCounts.withLock { $0[exercised] += 1 }
                        }
                        completedCount.withLock { $0 += 1 }
                    }
                }
                coord.registerShardTask(shard: shard, task: task)
            }
        }

        let elapsedSec = Double(DispatchTime.now().uptimeNanoseconds - runStartNs) / 1_000_000_000.0
        let totalDone = completedCount.withLock { $0 }

        let counts = scenarioCounts.withLock { $0 }
        let totalExercised = counts.reduce(0, +)
        let scenarioSummary = (0..<counts.count).map { "s\($0)=\(counts[$0])" }.joined(separator: " ")

        switch outcome {
        case .watchdogTimeout(let report):
            print("STRESS_SIGNALING_WATCHDOG_TIMEOUT seed=\(config.seedHex) completed=\(totalDone)/\(config.totalCount) exercised=\(totalExercised) \(scenarioSummary) elapsed=\(String(format: "%.2f", elapsedSec))s\n\(report)")
            fflush(stdout)
            XCTFail("Watchdog timeout (\(String(format: "%.1f", config.watchdogSeconds))s no progress) on seed=\(config.seedHex):\n\(report)")
            return
        case .failed, .completed:
            break
        }

        let recordedFailures = failures.withLock { $0 }
        if !recordedFailures.isEmpty {
            print("STRESS_SIGNALING_FAILED seed=\(config.seedHex) completed=\(totalDone)/\(config.totalCount) exercised=\(totalExercised) \(scenarioSummary) elapsed=\(String(format: "%.2f", elapsedSec))s")
            fflush(stdout)
            XCTFail(recordedFailures.joined(separator: "\n"))
            return
        }
        print("STRESS_SIGNALING_SCENARIOS seed=\(config.seedHex) exercised=\(totalExercised)/\(config.totalCount) \(scenarioSummary)")
        print("STRESS_SIGNALING_DONE seed=\(config.seedHex) completed=\(totalDone)/\(config.totalCount) elapsed=\(String(format: "%.2f", elapsedSec))s")
        fflush(stdout)
        XCTAssertEqual(totalDone, config.totalCount, "Expected all \(config.totalCount) interleavings to complete (seed=\(config.seedHex))")
        XCTAssertEqual(totalExercised, config.totalCount, "Every interleaving must genuinely exercise its selected scenario (seed=\(config.seedHex))")
        if config.totalCount >= 90 {
            for s in 0..<counts.count {
                XCTAssertGreaterThan(counts[s], 0, "Scenario s\(s) was never exercised across \(config.totalCount) interleavings (seed=\(config.seedHex))")
            }
        }
    }

    /// regression: verifies the explicit stress driver outcomes distinguish a read timeout
    /// (missing response) from an explicit wire rejection (`RejectPlain`/`PairReject`) or clean peer close.
    func testStressDriverDistinguishesTimeoutFromExpectedRejection() async {
        let tracker = StressDescriptorTracker()
        let clock = StressSignalingClock(startMs: 1_000)
        let key = Self.makeDeterministicKey(seed: 0x1234)
        let record = PeerRecord(id: Self.deviceIDs[0], revision: UUID(), name: "iPad", key: key, endpoint: nil)!

        // 1. Silent server (never replies to Hello) -> must report .timedOut(step: "readChallenge").
        do {
            let pair = Self.makeStressPair(tracker: tracker, peerIP: Self.peerIPs[0])
            let silentTransport = StressTransportListener(port: Self.basePort, tracker: tracker, startGate: nil)
            _ = await silentTransport.start(onNewConnection: { _ in }, onRuntimeFailure: { _ in })
            defer {
                pair.client.close()
                pair.server.close()
            }
            let outcome = await Self.driveClientSessionToOffer(
                pair: pair,
                transport: silentTransport,
                record: record,
                clock: clock,
                seed: 1,
                ioTimeoutMs: 80
            )
            if case .timedOut(let step) = outcome {
                XCTAssertEqual(step, "readChallenge")
            } else {
                XCTFail("Expected .timedOut(readChallenge) when server never replies, got \(outcome)")
            }
            await silentTransport.stop()
        }

        // 2. Explicit RejectPlain on Hello -> must report .expectedRejectedBeforeOffer, NOT .timedOut.
        do {
            let pair = Self.makeStressPair(tracker: tracker, peerIP: Self.peerIPs[0])
            let rejectTransport = StressTransportListener(port: Self.basePort, tracker: tracker, startGate: nil)
            _ = await rejectTransport.start(
                onNewConnection: { conn in
                    Task {
                        _ = await conn.readFrame(timeoutMs: 10_000)
                        _ = await conn.writeFrame(WireFrame(type: .rejectPlain, body: Data([1])), isFinal: true, timeoutMs: 10_000)
                        conn.close()
                    }
                },
                onRuntimeFailure: { _ in }
            )
            defer {
                pair.client.close()
                pair.server.close()
            }
            let outcome = await Self.driveClientSessionToOffer(
                pair: pair,
                transport: rejectTransport,
                record: record,
                clock: clock,
                seed: 2,
                ioTimeoutMs: 15_000
            )
            if case .expectedRejectedBeforeOffer(let reason) = outcome {
                XCTAssertEqual(reason, 1)
            } else {
                XCTFail("Expected .expectedRejectedBeforeOffer(1), got \(outcome)")
            }
            await rejectTransport.stop()
        }

        // 3. Silent server on PairInit -> must report .timedOut(step: "readPairResp").
        do {
            var rng = SplitMix64(seed: 0x5678)
            let code = Self.makeDeterministicPairingCode(&rng)
            let pair = Self.makeStressPair(tracker: tracker, peerIP: Self.peerIPs[0])
            let silentTransport = StressTransportListener(port: Self.basePort, tracker: tracker, startGate: nil)
            _ = await silentTransport.start(onNewConnection: { _ in }, onRuntimeFailure: { _ in })
            defer {
                pair.client.close()
                pair.server.close()
            }
            let outcome = await Self.driveClientPairingReturningOutcome(
                pair: pair,
                transport: silentTransport,
                deviceID: Self.deviceIDs[0],
                code: code,
                port: Self.basePort,
                clock: clock,
                ioTimeoutMs: 80
            )
            if case .timedOut(let step) = outcome {
                XCTAssertEqual(step, "readPairResp")
            } else {
                XCTFail("Expected .timedOut(readPairResp) when pairing server never replies, got \(outcome)")
            }
            await silentTransport.stop()
        }

        // 4. Explicit PairReject on PairInit -> must report .expectedRejected, NOT .timedOut.
        do {
            var rng = SplitMix64(seed: 0x9ABC)
            let code = Self.makeDeterministicPairingCode(&rng)
            let pair = Self.makeStressPair(tracker: tracker, peerIP: Self.peerIPs[0])
            let rejectTransport = StressTransportListener(port: Self.basePort, tracker: tracker, startGate: nil)
            _ = await rejectTransport.start(
                onNewConnection: { conn in
                    Task {
                        _ = await conn.readFrame(timeoutMs: 10_000)
                        _ = await conn.writeFrame(WireFrame(type: .pairReject, body: Data([2])), isFinal: true, timeoutMs: 10_000)
                        conn.close()
                    }
                },
                onRuntimeFailure: { _ in }
            )
            defer {
                pair.client.close()
                pair.server.close()
            }
            let outcome = await Self.driveClientPairingReturningOutcome(
                pair: pair,
                transport: rejectTransport,
                deviceID: Self.deviceIDs[0],
                code: code,
                port: Self.basePort,
                clock: clock,
                ioTimeoutMs: 15_000
            )
            if case .expectedRejected(let step, let reason) = outcome {
                XCTAssertEqual(step, "readPairResp")
                XCTAssertEqual(reason, 2)
            } else {
                XCTFail("Expected .expectedRejected(readPairResp, 2), got \(outcome)")
            }
            await rejectTransport.stop()
        }
    }

    /// regression: verifies `VirtualSignalingClock.settle` and `.run` return `false`
    /// explicitly when the readiness barrier expires instead of advancing virtual time through an
    /// unresolved transition to future timers.
    func testVirtualClockFailsExplicitlyWithoutAdvancingWhenReadinessNeverResolves() async {
        let clock = VirtualSignalingClock(startMs: 0)
        let fired = LockedBox(false)
        clock.schedule(at: 500) {
            fired.withLock { $0 = true }
        }

        let start = ContinuousClock.now
        let settled = await clock.run(
            until: 3_000,
            readyToAdvance: { false },
            wallTimeoutMs: 120,
            stopWhen: { false }
        )
        let elapsed = ContinuousClock.now - start

        XCTAssertFalse(settled, "VirtualSignalingClock.run must return false when readiness barrier expires")
        XCTAssertEqual(clock.nowMs(), 0, "Virtual time must NOT advance through an unresolved readiness transition")
        XCTAssertFalse(fired.value, "Future timer at 500ms must NOT fire when settlement failed at 0ms")
        // Prompt wall-clock timeout expiry check: strict 1 s locally, widened to 5 s under SKYMIC_SLOW_MACHINE=1.
        XCTAssertLessThan(elapsed, isSlowMachine ? .seconds(5) : .seconds(1), "Settlement expiry should fail promptly at wallTimeoutMs (elapsed: \(elapsed))")
    }

    /// regression: a shard that never reaches `beginSequence` must still have a
    /// monitored pre-launch deadline and trigger a clear watchdog timeout.
    func testWatchdogFiresPromptlyWhenShardNeverStarts() async {
        let coordinator = StressWatchdogCoordinator(
            baseSeed: 0xABCD_0001,
            shardCount: 2,
            watchdogTimeoutNs: 250_000_000
        )

        let start = ContinuousClock.now
        let outcome = await coordinator.run { coord in
            // Shard 1 starts and finishes normally; shard 0 never calls beginSequence.
            let t1 = Task {
                let diag = StressSequenceDiagnostics(
                    shard: 1,
                    baseSeed: 0xABCD_0001,
                    sequenceIndex: 0,
                    sequenceSeed: 1
                )
                coord.beginSequence(shard: 1, diagnostics: diag)
                coord.markShardFinished(1)
            }
            coord.registerShardTask(shard: 1, task: t1)
        }
        let elapsed = ContinuousClock.now - start

        // Watchdog expiry latency: strict 2 s locally, widened to 6 s under SKYMIC_SLOW_MACHINE=1.
        XCTAssertLessThan(elapsed, isSlowMachine ? .seconds(6) : .seconds(2), "Watchdog must fire promptly for unstarted shard (elapsed: \(elapsed))")
        switch outcome {
        case .watchdogTimeout(let report):
            XCTAssertTrue(report.contains("shard=0"), "Report must identify stalled unstarted shard 0:\n\(report)")
            XCTAssertTrue(report.contains("NOT_STARTED"), "Report must flag shard 0 as NOT_STARTED:\n\(report)")
        default:
            XCTFail("Expected .watchdogTimeout for unstarted shard, got \(outcome)")
        }
    }

    /// regression: deliberately holding fake locks AND blocking a worker's task
    /// cancellation handler must NEVER hang the watchdog. The watchdog resolves timeout from
    /// independently maintained progress data, uses non-blocking lock attempts (`<LOCK_HELD>`),
    /// resumes XCTest first, and cancels workers separately.
    func testWatchdogFiresPromptlyWithHeldFakeLockAndBlockedCancelHandler() async {
        let tracker = StressDescriptorTracker()
        let gate = StressGate()
        let pair = Self.makeStressPair(tracker: tracker, peerIP: Self.peerIPs[0])
        let vClock = VirtualSignalingClock(startMs: 0)
        let locksAcquiredExp = expectation(description: "background thread acquired fake locks")
        let holderDoneExp = expectation(description: "background thread released fake locks")
        let releaseLocks = DispatchSemaphore(value: 0)
        let cancelRelease = DispatchSemaphore(value: 0)
        defer {
            releaseLocks.signal()
            releaseLocks.signal()
            cancelRelease.signal()
        }

        // Deliberately hold fake locks across the watchdog deadline on a background thread.
        DispatchQueue.global(qos: .userInitiated).async {
            gate.withLockHeldForTesting {
                pair.server.withLockHeldForTesting {
                    vClock.withLockHeldForTesting {
                        locksAcquiredExp.fulfill()
                        _ = releaseLocks.wait(timeout: .now() + 15)
                    }
                }
            }
            holderDoneExp.fulfill()
        }
        await fulfillment(of: [locksAcquiredExp], timeout: 10.0)

        let coordinator = StressWatchdogCoordinator(
            baseSeed: 0xBEEF_0002,
            shardCount: 1,
            watchdogTimeoutNs: isSlowMachine ? 1_000_000_000 : 250_000_000
        )

        let start = ContinuousClock.now
        let outcome = await coordinator.run { coord in
            let diag = StressSequenceDiagnostics(
                shard: 0,
                baseSeed: 0xBEEF_0002,
                sequenceIndex: 7,
                sequenceSeed: 0x7777
            )
            diag.setScenario(3)
            diag.recordStep("held-lock-stall")
            diag.addProvider("gate") { gate.debugState() }
            diag.addProvider("pair") { pair.debugState() }
            diag.addProvider("vClock") { vClock.debugWaitSnapshot() }
            // Register sequence synchronously before spawning worker Task so a runner scheduling pause
            // cannot fire NOT_STARTED before `held-lock-stall` is recorded.
            coord.beginSequence(shard: 0, diagnostics: diag)

            let task = Task {
                // Stall inside a wait whose cancellation handler ALSO blocks on a semaphore!
                await diag.withWait("blockedWait", detail: { gate.debugState() }) {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            DispatchQueue.global(qos: .utility).async {
                                _ = releaseLocks.wait(timeout: .now() + 15)
                                cont.resume()
                            }
                        }
                    } onCancel: {
                        // Deliberately block inside the cancellation handler until test teardown.
                        _ = cancelRelease.wait(timeout: .now() + 15)
                    }
                }
                coord.markShardFinished(0)
            }
            coord.registerShardTask(shard: 0, task: task)
        }
        let elapsed = ContinuousClock.now - start

        // Release locks and blocked cancellation handler now that watchdog has already resolved.
        releaseLocks.signal()
        releaseLocks.signal()
        cancelRelease.signal()
        await fulfillment(of: [holderDoneExp], timeout: 15.0)
        pair.client.close()
        pair.server.close()

        // Non-blocking watchdog under held locks: strict 2 s locally, widened to 6 s under SKYMIC_SLOW_MACHINE=1.
        XCTAssertLessThan(elapsed, isSlowMachine ? .seconds(6) : .seconds(2), "Watchdog must not block on held fake locks or blocked cancellation handler (elapsed: \(elapsed))")
        switch outcome {
        case .watchdogTimeout(let report):
            XCTAssertTrue(report.contains("held-lock-stall"), "Report must include independent step trace:\n\(report)")
            XCTAssertTrue(report.contains("blockedWait"), "Report must include outstanding wait label:\n\(report)")
            XCTAssertTrue(report.contains("<LOCK_HELD>"), "Report must record non-blocking <LOCK_HELD> snapshots:\n\(report)")
        default:
            XCTFail("Expected .watchdogTimeout when fake locks are held, got \(outcome)")
        }
    }

    // MARK: - Single Deterministic Interleaving

    private struct InterleavingOutcome: Sendable {
        let exercisedScenario: Int?
        let failure: String?

        static func passed(scenario: Int) -> InterleavingOutcome {
            InterleavingOutcome(exercisedScenario: scenario, failure: nil)
        }

        static func failed(_ message: String) -> InterleavingOutcome {
            InterleavingOutcome(exercisedScenario: nil, failure: message)
        }
    }

    private enum StressOfferDriverOutcome: Equatable, Sendable {
        case offerSent
        case expectedRejectedBeforeOffer(reason: UInt8?)
        case closedBeforeOffer(step: String)
        case timedOut(step: String)
        case protocolFailure(step: String, detail: String)
    }

    private enum StressPairingDriverOutcome: Sendable {
        case completed(PeerRecord)
        case expectedRejected(step: String, reason: UInt8?)
        case closedByPeer(step: String)
        case timedOut(step: String)
        case protocolFailure(step: String, detail: String)
    }

    private static func runSingleInterleaving(
        index: Int,
        baseSeed: UInt64,
        config: StressRunConfiguration,
        diag: StressSequenceDiagnostics
    ) async -> InterleavingOutcome {
        var rng = SplitMix64(seed: baseSeed ^ (UInt64(index) &* 0x9E37_79B9_7F4A_7C15))
        let clock = StressSignalingClock(startMs: 1_000)
        let tracker = StressDescriptorTracker()
        let ledger = StressTicketLedger()
        diag.addProvider("tracker") {
            tracker.debugSummaryNonBlocking()
        }

        let initialKey = makeDeterministicKey(seed: rng.next())
        let initialRev = makeDeterministicUUID(&rng)
        let initialDevID = deviceIDs[Int(rng.next() % UInt64(deviceIDs.count))]
        let initialRec = PeerRecord(id: initialDevID, revision: initialRev, name: "iPad0", key: initialKey, endpoint: nil)!
        let startPaired = (rng.next() & 1) == 0

        let serverStore = InMemoryPairingStore(active: startPaired ? [initialRec] : [])
        var knownRecords: [UUID: PeerRecord] = startPaired ? [initialRev: initialRec] : [:]
        var seenRevisions: Set<UUID> = startPaired ? [initialRev] : []

        // In ~50% of runs, inject an adversarial `newRevision` generator that tries to reuse
        // previously observed revisions on its first 1..2 calls before yielding a fresh UUID,
        // proving `replaceCredential` / `RevisionAllocator` NEVER reuses a revision.
        let useAdversarialRevisions = (rng.next() & 1) == 0
        let advSeed = rng.next()
        let advState = OSAllocatedUnfairLock(initialState: (rng: SplitMix64(seed: advSeed), reusedCount: 0, lastGiven: initialRev))
        let revisionGenerator: @Sendable () -> UUID = {
            advState.withLock { s in
                if useAdversarialRevisions && s.reusedCount < 2 {
                    s.reusedCount += 1
                    return s.lastGiven
                }
                s.reusedCount = 0
                let fresh = Self.makeDeterministicUUID(&s.rng)
                s.lastGiven = fresh
                return fresh
            }
        }

        let credEventEpoch = OSAllocatedUnfairLock(initialState: 0)
        let executor = CoreCredentialExecutor(
            localID: idR,
            localName: "MacStress",
            store: serverStore,
            clock: clock,
            newRevision: revisionGenerator,
            callbacks: CoreServerCallbacks(
                onStagedPending: { _, _, _ in
                    credEventEpoch.withLock { $0 += 1 }
                },
                onPromoted: { _, _ in
                    credEventEpoch.withLock { $0 += 1 }
                },
                onForgot: { _, _, _ in
                    credEventEpoch.withLock { $0 += 1 }
                },
                onCredentialChanged: { _, _ in
                    credEventEpoch.withLock { $0 += 1 }
                }
            )
        )

        let proxy = StressAuthorityProxy(inner: executor)
        let stressCodec = StressControlledServerCodec(
            inner: CoreServerSignalingCodec(executor: executor),
            proxy: proxy
        )

        let initialPeers = Set(peerIPs)
        let initialIdentity = TailscaleIdentity(selfAddress: serverIP, peerAddresses: initialPeers)!
        let idProvider = StressIdentityProvider(initial: .success(initialIdentity))
        let ifaceProvider = StubInterfaceProvider([
            LocalInterfaceAddress(name: "utun4", index: serverIndex, address: serverIP),
        ])
        let listenerFactory = StressTransportListenerFactory(tracker: tracker)

        // Track monotonic onStateChange tokens and published listening tokens: no superseded older reconcile
        // may EVER report after a newer one, and discarded startups must never publish `.listening`.
        let stateTokenTracker = OSAllocatedUnfairLock(initialState: (lastToken: UInt64(0), violation: Optional<String>.none, listeningTokens: Set<UInt64>()))
        let listenerFailedCount = OSAllocatedUnfairLock(initialState: 0)

        let listener = SignalingListener(
            configuration: SignalingListenerConfiguration(
                maxPendingConnections: Timing.maxPendingConnections,
                maxPendingConnectionsPerSource: Timing.maxPendingConnectionsPerSource,
                frameWaitTimeoutMs: 15_000,
                listenerStartupTimeoutMs: 15_000
            ),
            codec: stressCodec,
            identityProvider: idProvider,
            interfaceProvider: ifaceProvider,
            listenerFactory: listenerFactory,
            clock: clock,
            callbacks: SignalingListenerCallbacks(
                onStateChange: { token, state, _ in
                    stateTokenTracker.withLock { s in
                        if token < s.lastToken && s.violation == nil {
                            s.violation = "Superseded reconcile reported stale token \(token) after \(s.lastToken) (state=\(state))"
                        } else if token > s.lastToken {
                            s.lastToken = token
                        }
                        if case .listening = state {
                            s.listeningTokens.insert(token)
                        }
                    }
                },
                onListenerFailed: { _ in
                    listenerFailedCount.withLock { $0 += 1 }
                },
                onOffer: { linkID, ticket, _, revision, session, boundary, _ in
                    ledger.recordOffer(
                        linkID: linkID,
                        ticket: ticket,
                        session: session,
                        revision: revision,
                        remoteIP: boundary.remoteAddress
                    )
                },
                onTicketCancelled: { linkID, ticket in
                    ledger.recordCancelled(linkID: linkID, ticket: ticket)
                },
                onReplied: { linkID, ticket, _ in
                    ledger.recordReplied(linkID: linkID, ticket: ticket)
                }
            )
        )

        var nextToken: UInt64 = 1
        var currentPort: UInt16 = basePort
        var allowedPeers: Set<String> = initialPeers
        var backgroundTasks: [Task<Void, Never>] = []
        var activeConnections: [StressPair] = []
        var activePairingCode: PairingCode?
        var opTrace: [String] = []

        // Start listening initially in ~85% of interleavings (remaining ~15% start from stopped!).
        diag.addProvider("transports") { listenerFactory.debugSummary() }
        if rng.next() % 100 < 85 {
            opTrace.append("init-listen(\(currentPort))")
            diag.recordStep("init-listen(\(currentPort))")
            _ = await diag.withWait("init.reconcile") {
                await listener.reconcile(token: nextToken, port: currentPort)
            }
            nextToken &+= 1
        }

        // Choose a randomized scenario mix (0..<9) covering Offer races, pairing revocations,
        // overlapping reconciles across all await boundaries, pending promotion revocation,
        // credential replacement during a held Offer, server network errors, client staggered-connect errors
        // staggered-connect network errors (including vanished-interface ENXIO), startup interrupted
        // by executor.stop() or runtime failure while transport.start() is suspended, and mixed runs.
        let scenario = Int(rng.next() % 9)
        opTrace.append("scenario(\(scenario))")
        diag.setScenario(scenario)
        diag.recordStep("scenario(\(scenario))")

        var exercisedScenario: Int?

        switch scenario {
        case 0:
            // Race: Offer accepted with suspension right BEFORE or AFTER acceptOfferOnAuthority
            // interleaved with disconnect / eviction / revocation / replacement / closeConnection / rebind / stop!
            guard await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                  let peerIP = allowedPeers.first,
                  let transport = listenerFactory.latestActiveListener()
            else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 0 setup failed: listener did not become active")
            }
            var activeRec = activePeerRecord(from: serverStore, known: knownRecords)
            if activeRec == nil {
                let seedRec = makeFreshRecord(&rng)
                guard let seededRev = try? await executor.replaceCredential(id: seedRec.id, name: seedRec.name, key: seedRec.key) else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 0 setup failed: could not seed active credential")
                }
                if !seenRevisions.insert(seededRev).inserted {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Revision reuse violated when seeding scenario 0: \(seededRev)")
                }
                let rec = PeerRecord(id: seedRec.id, revision: seededRev, name: seedRec.name, key: seedRec.key, endpoint: nil)!
                knownRecords[seededRev] = rec
                activeRec = rec
            }
            guard let activeRec else {
                return .failed("Scenario 0 setup failed: missing active credential")
            }

            let pauseAfter = (rng.next() & 1) == 0
            let gate = StressGate()
            diag.addProvider("s0.gate") { gate.debugState() }
            if pauseAfter {
                stressCodec.armAfterAcceptOfferGate(gate)
            } else {
                stressCodec.armBeforeFrameGate(frameType: FrameType.offer.rawValue, gate: gate)
            }

            let holdFinal = (rng.next() & 1) == 0
            let pair = makeStressPair(tracker: tracker, peerIP: peerIP, holdServerFinalWrite: holdFinal)
            pair.server.setOnClose { gate.cancelWaitIfNeverEntered() }
            activeConnections.append(pair)
            diag.addProvider("s0.pair") { pair.debugState() }
            diag.recordStep("s0:start(pauseAfter=\(pauseAfter),holdFinal=\(holdFinal))")
            let offerSeed = rng.next()
            let offerOutcomeBox = OSAllocatedUnfairLock(initialState: Optional<StressOfferDriverOutcome>.none)
            let offerTask = Task(priority: config.innerPriority(for: 0)) {
                let res = await driveClientSessionToOffer(
                    pair: pair,
                    transport: transport,
                    record: activeRec,
                    clock: clock,
                    seed: offerSeed
                )
                offerOutcomeBox.withLock { $0 = res }
                if res != .offerSent {
                    gate.cancelWaitIfNeverEntered()
                }
            }
            backgroundTasks.append(offerTask)

            // Wait until the Offer hits our exact controlled suspension gate (or connection ended early).
            let hitGate = await diag.withWait("s0.waitGate", detail: { gate.debugState() }) {
                await gate.waitUntilEntered()
            }
            diag.recordStep("s0:hitGate=\(hitGate)")
            guard hitGate else {
                gate.release()
                await diag.withWait("s0.awaitOfferTaskNoHit", detail: { pair.debugState() }) {
                    await offerTask.value
                }
                let driverOutcome = offerOutcomeBox.withLock { $0 }
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 0 did not reach Offer gate (pauseAfter=\(pauseAfter), driverOutcome=\(String(describing: driverOutcome)), pair=\(pair.debugState()))")
            }

            // Run competing disruptive operation DURING the suspension window!
            let disruptor = Int(rng.next() % 7)
            switch disruptor {
            case 0:
                // Client disconnect during offer window
                pair.client.close()
            case 1:
                // Peer eviction during offer window
                await executor.evictPeer(peerIP)
                allowedPeers.remove(peerIP)
                await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
            case 2:
                // Revoke active credential during offer window
                _ = try? await executor.revokeDevice(revision: activeRec.revision)
            case 3:
                // Replace active credential during offer window
                let fresh = makeFreshRecord(&rng)
                if let freshRev = try? await executor.replaceCredential(id: fresh.id, name: fresh.name, key: fresh.key) {
                    if !seenRevisions.insert(freshRev).inserted {
                        gate.release()
                        await cleanupAfterInterleaving(
                            listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                            idProvider: idProvider, listenerFactory: listenerFactory,
                            backgroundTasks: backgroundTasks, activeConnections: activeConnections
                        )
                        return .failed("Revision reuse violated in scenario 0: \(freshRev)")
                    }
                    knownRecords[freshRev] = PeerRecord(id: fresh.id, revision: freshRev, name: fresh.name, key: fresh.key, endpoint: nil)!
                }
            case 4:
                // Scoped closeConnection during offer window
                await listener.closeConnection(pair.server.connectionID)
            case 5:
                // Listener rebind during offer window
                currentPort = (currentPort == basePort) ? (basePort + 1) : basePort
                _ = await listener.reconcile(token: nextToken, port: currentPort)
                nextToken &+= 1
            default:
                // Listener stop during offer window
                await listener.stop(token: nextToken)
                nextToken &+= 1
            }
            gate.release()
            await diag.withWait("s0.awaitOfferTask", detail: { pair.debugState() }) {
                await offerTask.value
            }
            if let driverOutcome = offerOutcomeBox.withLock({ $0 }), driverOutcome != .offerSent {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 0 driver did not complete Offer send cleanly: \(driverOutcome)")
            }
            exercisedScenario = 0

        case 1:
            // Race: Pairing exchange paused BEFORE PairConfirmI OR BEFORE PairDone, then revoked by
            // closeConnection / evictPeer / revokeDevice / replaceCredential / cancelPairingCode / stop / rebind!
            // Asserts Invariant 2: NO credential change by the revoked exchange!
            guard await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                  let peerIP = allowedPeers.first,
                  let transport = listenerFactory.latestActiveListener()
            else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 1 setup failed: listener did not become active")
            }

            let code = makeDeterministicPairingCode(&rng)
            activePairingCode = code
            guard (try? await executor.issuePairingCode(explicitCode: code)) != nil else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 1 setup failed: could not issue pairing code")
            }

            let pauseAtDone = (rng.next() & 1) == 0
            let gate = StressGate()
            let completedSignal = StressSignal()
            diag.addProvider("s1.gate") { gate.debugState() }
            diag.addProvider("s1.completedSignal") { completedSignal.debugState() }
            stressCodec.armBeforeFrameGate(
                frameType: pauseAtDone ? FrameType.pairDone.rawValue : FrameType.pairConfirmI.rawValue,
                gate: gate,
                onCompleted: completedSignal
            )

            let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
            pair.server.setOnClose { gate.cancelWaitIfNeverEntered() }
            activeConnections.append(pair)
            diag.addProvider("s1.pair") { pair.debugState() }
            diag.recordStep("s1:start(pauseAtDone=\(pauseAtDone))")
            let pairPort = currentPort
            let pairOutcomeBox = OSAllocatedUnfairLock(initialState: Optional<StressPairingDriverOutcome>.none)
            let pairTask = Task(priority: config.innerPriority(for: 1)) {
                defer { gate.cancelWaitIfNeverEntered() }
                let outcome = await driveClientPairingReturningOutcome(
                    pair: pair,
                    transport: transport,
                    deviceID: deviceIDs[0],
                    code: code,
                    port: pairPort,
                    clock: clock
                )
                pairOutcomeBox.withLock { $0 = outcome }
            }
            backgroundTasks.append(pairTask)

            let hitGate = await diag.withWait("s1.waitGate", detail: { gate.debugState() }) {
                await gate.waitUntilEntered()
            }
            diag.recordStep("s1:hitGate=\(hitGate)")
            guard hitGate else {
                gate.release()
                await diag.withWait("s1.awaitPairTaskNoHit", detail: { pair.debugState() }) {
                    await pairTask.value
                }
                let driverOutcome = pairOutcomeBox.withLock { $0 }
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 1 did not reach pairing gate (pauseAtDone=\(pauseAtDone), driverOutcome=\(String(describing: driverOutcome)), pair=\(pair.debugState()))")
            }

            // Revoke the pairing exchange using one of 6 revocation paths!
            let revoker = Int(rng.next() % 6)
            switch revoker {
            case 0:
                await listener.closeConnection(pair.server.connectionID)
            case 1:
                await executor.evictPeer(peerIP)
                allowedPeers.remove(peerIP)
                await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
            case 2:
                if let cur = try? await executor.credentialSummary().activeRevision {
                    _ = try? await executor.revokeDevice(revision: cur)
                } else {
                    await executor.closeConnection(pair.server.connectionID)
                }
            case 3:
                let fresh = makeFreshRecord(&rng)
                if let freshRev = try? await executor.replaceCredential(id: fresh.id, name: fresh.name, key: fresh.key) {
                    if !seenRevisions.insert(freshRev).inserted {
                        gate.release()
                        await cleanupAfterInterleaving(
                            listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                            idProvider: idProvider, listenerFactory: listenerFactory,
                            backgroundTasks: backgroundTasks, activeConnections: activeConnections
                        )
                        return .failed("Revision reuse violated in scenario 1: \(freshRev)")
                    }
                    knownRecords[freshRev] = PeerRecord(id: fresh.id, revision: freshRev, name: fresh.name, key: fresh.key, endpoint: nil)!
                }
            case 4:
                await listener.stop(token: nextToken)
                nextToken &+= 1
            default:
                currentPort = (currentPort == basePort) ? (basePort + 1) : basePort
                _ = await listener.reconcile(token: nextToken, port: currentPort)
                nextToken &+= 1
            }

            // Snapshot credential store & callback counter IMMEDIATELY after revocation!
            let snapBeforeRelease = try? serverStore.load()
            let epochBeforeRelease = credEventEpoch.withLock { $0 }

            // Release the revoked PairConfirmI or PairDone frame and wait until it
            // ACTUALLY finishes running on the credential executor before checking Invariant 2!
            diag.recordStep("s1:release(revoker=\(revoker))")
            gate.release()
            await diag.withWait("s1.completedSignal", detail: { completedSignal.debugState() }) {
                await completedSignal.wait()
            }
            await diag.withWait("s1.awaitPairTask", detail: { pair.debugState() }) {
                await pairTask.value
            }

            if let pairOutcome = pairOutcomeBox.withLock({ $0 }) {
                switch pairOutcome {
                case .timedOut(let step):
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 1 pairing driver timed out at \(step) (pauseAtDone=\(pauseAtDone), revoker=\(revoker))")
                case .protocolFailure(let step, let detail):
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 1 pairing driver protocol failure at \(step): \(detail)")
                case .completed, .expectedRejected, .closedByPeer:
                    break
                }
            }

            let snapAfterRelease = try? serverStore.load()
            let epochAfterRelease = credEventEpoch.withLock { $0 }

            if snapBeforeRelease?.active.map(\.revision) != snapAfterRelease?.active.map(\.revision)
                || snapBeforeRelease?.pending?.revision != snapAfterRelease?.pending?.revision
                || epochBeforeRelease != epochAfterRelease
            {
                await cleanupAfterInterleaving(
                    listener: listener,
                    executor: executor,
                    stressCodec: stressCodec,
                    proxy: proxy,
                    idProvider: idProvider,
                    listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks,
                    activeConnections: activeConnections
                )
                return .failed("Invariant 2 violated: revoked pairing exchange (pauseAtDone=\(pauseAtDone), revoker=\(revoker)) mutated credentials!")
            }
            exercisedScenario = 1

        case 2:
            // Race: Overlapping reconciles across ALL 7 await suspension boundaries
            // (`markListenerStopped`, `activateListener`, `currentIdentity`, `transportListener.start`,
            // `installIdentityFailure`, `isListenerActive`, `installReconcileIdentity`), verifying that
            // superseded older reconciles can NEITHER tear down NOR report over a newer reconcile!
            guard await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers) else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 2 setup failed: listener did not become active")
            }
            let gate = StressGate()
            let pausePoint = Int(rng.next() % 7)
            diag.addProvider("s2.gate") { gate.debugState() }
            diag.recordStep("s2:start(pausePoint=\(pausePoint))")
            let oldPort: UInt16?
            switch pausePoint {
            case 0:
                await proxy.armMarkListenerStoppedGate(gate)
                oldPort = (rng.next() & 1) == 0 ? nil : ((currentPort == basePort) ? (basePort + 1) : basePort)
            case 1:
                await proxy.armActivateListenerGate(gate)
                oldPort = (currentPort == basePort) ? (basePort + 1) : basePort
            case 2:
                await idProvider.armNextCallGate(gate)
                oldPort = (currentPort == basePort) ? (basePort + 1) : basePort
            case 3:
                listenerFactory.armNextStartGate(gate, succeedEvenIfStopped: (rng.next() & 1) == 0)
                oldPort = (currentPort == basePort) ? (basePort + 1) : basePort
            case 4:
                await idProvider.setDefault(.failure(TailscaleIdentityError.notRunning("overlap-fail")))
                await proxy.armInstallFailureGate(gate)
                oldPort = currentPort
            case 5:
                await proxy.armIsListenerActiveGate(gate)
                oldPort = currentPort
            default:
                await proxy.armInstallIdentityGate(gate)
                oldPort = (currentPort == basePort) ? (basePort + 1) : basePort
            }

            let tok1 = nextToken
            nextToken &+= 1
            let olderTask = Task(priority: config.innerPriority(for: 2)) {
                _ = await listener.reconcile(token: tok1, port: oldPort)
                gate.cancelWaitIfNeverEntered()
            }
            backgroundTasks.append(olderTask)

            // Wait until older reconcile hits our controlled suspension gate!
            let s2Entered = await diag.withWait("s2.waitUntilEntered", detail: { gate.debugState() }) {
                await gate.waitUntilEntered()
            }
            diag.recordStep("s2:entered=\(s2Entered)")
            guard s2Entered else {
                gate.release()
                await olderTask.value
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 2 did not reach reconcile gate (pausePoint=\(pausePoint))")
            }

            // Restore healthy identity if pausePoint 4 failed it, then run 1..2 overlapping newer reconciles!
            allowedPeers = Set(peerIPs)
            await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))

            let newerPort = basePort + 2
            let newerStopFirst = (rng.next() & 1) == 0
            if newerStopFirst {
                await listener.stop(token: nextToken)
                nextToken &+= 1
            }
            let expectNewerListening = (rng.next() % 4) != 0
            if expectNewerListening {
                currentPort = newerPort
                _ = await listener.reconcile(token: nextToken, port: currentPort)
                nextToken &+= 1
            }

            // Now release the older suspended reconcile/teardown/startup!
            diag.recordStep("s2:release")
            gate.release()
            await diag.withWait("s2.awaitOlderTask", detail: { gate.debugState() }) {
                await olderTask.value
            }

            if expectNewerListening {
                let afterOverlap = await listener.currentState
                if afterOverlap != .listening(address: serverIP, index: serverIndex, port: newerPort) {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Overlapping reconcile violation (pausePoint=\(pausePoint)): expected .listening(\(newerPort)), got \(afterOverlap)")
                }
            }
            exercisedScenario = 2

        case 3:
            // Race: Pending credential promotion via Offer revoked before Offer executes (Invariant 2).
            guard await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                  let peerIP = allowedPeers.first,
                  let transport = listenerFactory.latestActiveListener()
            else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 3 setup failed: listener did not become active")
            }

            let code = makeDeterministicPairingCode(&rng)
            guard (try? await executor.issuePairingCode(explicitCode: code)) != nil else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 3 setup failed: could not issue pairing code")
            }
            let pairLoop = makeStressPair(tracker: tracker, peerIP: peerIP, dropClientFinalWrite: true)
            activeConnections.append(pairLoop)
            let pairSetupOutcome = await driveClientPairingReturningOutcome(
                pair: pairLoop,
                transport: transport,
                deviceID: deviceIDs[1],
                code: code,
                port: currentPort,
                clock: clock
            )
            let pendingClientRec: PeerRecord
            switch pairSetupOutcome {
            case .completed(let rec):
                pendingClientRec = rec
            case .timedOut(let step):
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 3 required pairing setup timed out at \(step) (pair=\(pairLoop.debugState()))")
            case .expectedRejected(let step, let reason):
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 3 required pairing setup unexpectedly rejected at \(step) reason=\(String(describing: reason))")
            case .closedByPeer(let step):
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 3 required pairing setup closed prematurely at \(step)")
            case .protocolFailure(let step, let detail):
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 3 required pairing setup protocol failure at \(step): \(detail)")
            }

            guard (try? serverStore.load().pending) != nil else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 3 setup did not stage a pending credential on the server")
            }

            // Pending is now staged on server! Start a session Offer under pending, paused right before Offer!
            let gate = StressGate()
            let completedSignal = StressSignal()
            diag.addProvider("s3.gate") { gate.debugState() }
            diag.addProvider("s3.completedSignal") { completedSignal.debugState() }
            stressCodec.armBeforeFrameGate(
                frameType: FrameType.offer.rawValue,
                gate: gate,
                onCompleted: completedSignal
            )
            let sessPair = makeStressPair(tracker: tracker, peerIP: peerIP)
            sessPair.server.setOnClose { gate.cancelWaitIfNeverEntered() }
            activeConnections.append(sessPair)
            diag.addProvider("s3.pair") { sessPair.debugState() }
            diag.recordStep("s3:startPendingOffer")
            let sessSeed = rng.next()
            let sessOutcomeBox = OSAllocatedUnfairLock(initialState: Optional<StressOfferDriverOutcome>.none)
            let sessTask = Task(priority: config.innerPriority(for: 3)) {
                let res = await driveClientSessionToOffer(
                    pair: sessPair,
                    transport: transport,
                    record: pendingClientRec,
                    clock: clock,
                    seed: sessSeed
                )
                sessOutcomeBox.withLock { $0 = res }
                if res != .offerSent {
                    gate.cancelWaitIfNeverEntered()
                }
            }
            backgroundTasks.append(sessTask)

            let hit = await diag.withWait("s3.waitGate", detail: { gate.debugState() }) {
                await gate.waitUntilEntered()
            }
            diag.recordStep("s3:hit=\(hit)")
            guard hit else {
                gate.release()
                await diag.withWait("s3.awaitSessTaskNoHit", detail: { sessPair.debugState() }) {
                    await sessTask.value
                }
                let sessOutcome = sessOutcomeBox.withLock { $0 }
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 3 did not reach pending-Offer gate (driverOutcome=\(String(describing: sessOutcome)), pair=\(sessPair.debugState()))")
            }

            // Revoke this session exchange BEFORE Offer runs!
            let revoker = Int(rng.next() % 3)
            switch revoker {
            case 0:
                await listener.closeConnection(sessPair.server.connectionID)
            case 1:
                await executor.evictPeer(peerIP)
                allowedPeers.remove(peerIP)
                await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
            default:
                await listener.stop(token: nextToken)
                nextToken &+= 1
            }
            let snapBefore = try? serverStore.load()
            let epochBefore = credEventEpoch.withLock { $0 }
            diag.recordStep("s3:release(revoker=\(revoker))")
            gate.release()
            await diag.withWait("s3.completedSignal", detail: { completedSignal.debugState() }) {
                await completedSignal.wait()
            }
            await diag.withWait("s3.awaitSessTask", detail: { sessPair.debugState() }) {
                await sessTask.value
            }
            if let sessOutcome = sessOutcomeBox.withLock({ $0 }), sessOutcome != .offerSent {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 3 Offer driver failed unexpectedly: \(sessOutcome)")
            }
            let snapAfter = try? serverStore.load()
            let epochAfter = credEventEpoch.withLock { $0 }

            if snapBefore?.active.map(\.revision) != snapAfter?.active.map(\.revision)
                || snapBefore?.pending?.revision != snapAfter?.pending?.revision
                || epochBefore != epochAfter
            {
                await cleanupAfterInterleaving(
                    listener: listener,
                    executor: executor,
                    stressCodec: stressCodec,
                    proxy: proxy,
                    idProvider: idProvider,
                    listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks,
                    activeConnections: activeConnections
                )
                return .failed("Invariant 2 violated: revoked pending-promoting Offer exchange mutated credentials!")
            }
            exercisedScenario = 3

        case 4:
            // Race: Credential replacement DURING a held Offer (both same DeviceID and different DeviceID),
            // verifying fresh never-reused revision, immediate held-ticket cancellation, and that
            // `commitAnswer` cannot commit or invoke its closure after replacement!
            guard await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                  let peerIP = allowedPeers.first,
                  let transport = listenerFactory.latestActiveListener()
            else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 4 setup failed: listener did not become active")
            }

            var activeRec = activePeerRecord(from: serverStore, known: knownRecords)
            if activeRec == nil {
                let seedRec = makeFreshRecord(&rng)
                guard let seededRev = try? await executor.replaceCredential(id: seedRec.id, name: seedRec.name, key: seedRec.key) else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 4 setup failed: could not seed active credential")
                }
                if !seenRevisions.insert(seededRev).inserted {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Revision reuse violated when seeding scenario 4: \(seededRev)")
                }
                let rec = PeerRecord(id: seedRec.id, revision: seededRev, name: seedRec.name, key: seedRec.key, endpoint: nil)!
                knownRecords[seededRev] = rec
                activeRec = rec
            }
            guard let activeRec else {
                return .failed("Scenario 4 setup failed: missing active credential")
            }

            let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
            activeConnections.append(pair)
            let offerSeed = rng.next()
            let offerOutcome = await driveClientSessionToOffer(
                pair: pair,
                transport: transport,
                record: activeRec,
                clock: clock,
                seed: offerSeed
            )
            guard offerOutcome == .offerSent else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 4 Offer driver did not reach Offer send: \(offerOutcome)")
            }
            let held = await waitUntil(maxYields: 300) {
                await listener.pendingTicketCount >= 1
            }
            guard held, let heldMeta = ledger.latestLiveTicket() else {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 4 did not reach held Offer ticket state")
            }

            let sameDeviceID = (rng.next() & 1) == 0
            let nextDev = sameDeviceID ? activeRec.id : deviceIDs.first(where: { $0 != activeRec.id }) ?? activeRec.id
            let nextKey = makeDeterministicKey(seed: rng.next())
            let raceConcurrently = (rng.next() % 3) == 0

            if raceConcurrently {
                // Race replaceCredential against commitAnswer concurrently: Invariant 1
                // guarantees at most one terminal event and commit closure never runs on dead ticket.
                let replaceTask = Task { () -> Result<UUID, Error> in
                    do {
                        return .success(try await executor.replaceCredential(id: nextDev, name: "iPadRace", key: nextKey))
                    } catch {
                        return .failure(error)
                    }
                }
                let commitTask = Task {
                    _ = await listener.commitAnswer(
                        linkID: heldMeta.linkID,
                        ticket: heldMeta.ticket,
                        session: heldMeta.session,
                        sdp: Data("v=0\r\ns=race-ans\r\n".utf8)
                    ) { ctx in
                        ledger.recordCommitClosure(ticket: ctx.ticket)
                        return .commit
                    }
                }
                backgroundTasks.append(commitTask)
                switch await replaceTask.value {
                case .success(let newRev):
                    if !seenRevisions.insert(newRev).inserted {
                        await cleanupAfterInterleaving(
                            listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                            idProvider: idProvider, listenerFactory: listenerFactory,
                            backgroundTasks: backgroundTasks, activeConnections: activeConnections
                        )
                        return .failed("Revision reuse violated during concurrent held-Offer replacement: \(newRev)")
                    }
                    knownRecords[newRev] = PeerRecord(id: nextDev, revision: newRev, name: "iPadRace", key: nextKey, endpoint: nil)!
                case .failure(let err):
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 4 concurrent replaceCredential failed: \(err)")
                }
                await commitTask.value
            } else {
                // Deterministic sequential check: replaceCredential MUST cancel the held Offer
                // and return a brand-new revision; subsequent commitAnswer MUST fail without invoking commit!
                guard let newRev = try? await executor.replaceCredential(id: nextDev, name: "iPadRep", key: nextKey) else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 4 sequential replaceCredential failed")
                }
                if !seenRevisions.insert(newRev).inserted {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Revision reuse violated during held-Offer replacement: \(newRev)")
                }
                knownRecords[newRev] = PeerRecord(id: nextDev, revision: newRev, name: "iPadRep", key: nextKey, endpoint: nil)!

                let remainingTickets = await listener.pendingTicketCount
                let commitRan = OSAllocatedUnfairLock(initialState: false)
                let commitRes = await listener.commitAnswer(
                    linkID: heldMeta.linkID,
                    ticket: heldMeta.ticket,
                    session: heldMeta.session,
                    sdp: Data("v=0\r\ns=stale-ans\r\n".utf8)
                ) { _ in
                    commitRan.withLock { $0 = true }
                    return .commit
                }
                let didCommitRun = commitRan.withLock { $0 }
                if remainingTickets != 0 || didCommitRun || (try? commitRes.get()) != nil {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Held Offer survived replaceCredential: remainingTickets=\(remainingTickets) commitRan=\(didCommitRun) commitRes=\(commitRes)")
                }
            }
            exercisedScenario = 4

        case 5:
            // Race: Server-side network errors — bind failure (EADDRINUSE / EADDRNOTAVAIL) + recovery,
            // live transport runtime failure during held Offer, unsolicited trailing frame after Offer,
            // or final Answer write drop!
            let netSubcase = Int(rng.next() % 4)
            switch netSubcase {
            case 0:
                // Bind error followed by recovery reconcile on a clean port.
                let errPort = basePort + 3
                let err: SignalingBindError = (rng.next() & 1) == 0 ? .portInUse(errPort) : .failed("EADDRNOTAVAIL")
                listenerFactory.armNextBindError(err)
                let (st, _) = await listener.reconcile(token: nextToken, port: errPort)
                nextToken &+= 1
                let expectedFailure = (err == .portInUse(errPort)) ? (st == .portInUse(errPort)) : {
                    if case .unavailable = st { return true }
                    return false
                }()
                if !expectedFailure {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Bind error state mismatch: injected \(err), got \(st)")
                }
                // Recover on clean port
                currentPort = basePort
                let (recState, _) = await listener.reconcile(token: nextToken, port: currentPort)
                nextToken &+= 1
                if recState != .listening(address: serverIP, index: serverIndex, port: currentPort) {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 0 recovery failed: got \(recState)")
                }

            case 1:
                // Live runtime transport failure while an Offer ticket is held.
                guard await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                      let peerIP = allowedPeers.first,
                      let transport = listenerFactory.latestActiveListener()
                else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 1 setup failed: listener did not become active")
                }
                var activeRec = activePeerRecord(from: serverStore, known: knownRecords)
                if activeRec == nil {
                    let seedRec = makeFreshRecord(&rng)
                    if let seededRev = try? await executor.replaceCredential(id: seedRec.id, name: seedRec.name, key: seedRec.key) {
                        if !seenRevisions.insert(seededRev).inserted {
                            await cleanupAfterInterleaving(
                                listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                idProvider: idProvider, listenerFactory: listenerFactory,
                                backgroundTasks: backgroundTasks, activeConnections: activeConnections
                            )
                            return .failed("Revision reuse violated when seeding scenario 5.1: \(seededRev)")
                        }
                        let rec = PeerRecord(id: seedRec.id, revision: seededRev, name: seedRec.name, key: seedRec.key, endpoint: nil)!
                        knownRecords[seededRev] = rec
                        activeRec = rec
                    }
                }
                guard let activeRec else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 1 setup failed: missing active credential")
                }
                let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
                activeConnections.append(pair)
                let offerOutcome = await driveClientSessionToOffer(pair: pair, transport: transport, record: activeRec, clock: clock, seed: rng.next())
                guard offerOutcome == .offerSent,
                      await waitUntil(maxYields: 250, { await listener.pendingTicketCount >= 1 })
                else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 1 did not reach held Offer ticket (driverOutcome=\(offerOutcome))")
                }
                let failedBefore = listenerFailedCount.withLock { $0 }
                transport.injectRuntimeFailure("ENETDOWN")
                let failedObserved = await waitUntil(maxYields: 300) {
                    guard listenerFailedCount.withLock({ $0 }) > failedBefore else { return false }
                    return await listener.pendingTicketCount == 0
                }
                if !failedObserved {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Live runtime failure did not notify onListenerFailed or clear held tickets")
                }
                if (rng.next() & 1) == 0 {
                    _ = await listener.reconcile(token: nextToken, port: currentPort)
                    nextToken &+= 1
                }

            case 2:
                // Unsolicited trailing frame sent while Offer ticket is held -> disconnect watch cancels ticket.
                guard await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                      let peerIP = allowedPeers.first,
                      let transport = listenerFactory.latestActiveListener()
                else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 2 setup failed: listener did not become active")
                }
                var activeRec = activePeerRecord(from: serverStore, known: knownRecords)
                if activeRec == nil {
                    let seedRec = makeFreshRecord(&rng)
                    if let seededRev = try? await executor.replaceCredential(id: seedRec.id, name: seedRec.name, key: seedRec.key) {
                        if !seenRevisions.insert(seededRev).inserted {
                            await cleanupAfterInterleaving(
                                listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                idProvider: idProvider, listenerFactory: listenerFactory,
                                backgroundTasks: backgroundTasks, activeConnections: activeConnections
                            )
                            return .failed("Revision reuse violated when seeding scenario 5.2: \(seededRev)")
                        }
                        let rec = PeerRecord(id: seedRec.id, revision: seededRev, name: seedRec.name, key: seedRec.key, endpoint: nil)!
                        knownRecords[seededRev] = rec
                        activeRec = rec
                    }
                }
                guard let activeRec else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 2 setup failed: missing active credential")
                }
                let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
                activeConnections.append(pair)
                let offerOutcome = await driveClientSessionToOffer(pair: pair, transport: transport, record: activeRec, clock: clock, seed: rng.next())
                guard offerOutcome == .offerSent,
                      await waitUntil(maxYields: 250, { await listener.pendingTicketCount >= 1 })
                else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 2 did not reach held Offer ticket (driverOutcome=\(offerOutcome))")
                }
                pair.client.injectUnsolicitedFrameToPeer(WireFrame(type: .rejectPlain, body: Data([9])))
                let cleared = await waitUntil(maxYields: 250) { await listener.pendingTicketCount == 0 }
                if !cleared {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Unsolicited trailing frame did not cancel held Offer ticket")
                }

            default:
                // Server final Answer write drops with network error -> ticket settles cleanly without leak.
                guard await ensureListening(listener, token: &nextToken, port: currentPort, idProvider: idProvider, allowedPeers: &allowedPeers),
                      let peerIP = allowedPeers.first,
                      let transport = listenerFactory.latestActiveListener()
                else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 3 setup failed: listener did not become active")
                }
                var activeRec = activePeerRecord(from: serverStore, known: knownRecords)
                if activeRec == nil {
                    let seedRec = makeFreshRecord(&rng)
                    if let seededRev = try? await executor.replaceCredential(id: seedRec.id, name: seedRec.name, key: seedRec.key) {
                        if !seenRevisions.insert(seededRev).inserted {
                            await cleanupAfterInterleaving(
                                listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                idProvider: idProvider, listenerFactory: listenerFactory,
                                backgroundTasks: backgroundTasks, activeConnections: activeConnections
                            )
                            return .failed("Revision reuse violated when seeding scenario 5.3: \(seededRev)")
                        }
                        let rec = PeerRecord(id: seedRec.id, revision: seededRev, name: seedRec.name, key: seedRec.key, endpoint: nil)!
                        knownRecords[seededRev] = rec
                        activeRec = rec
                    }
                }
                guard let activeRec else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 3 setup failed: missing active credential")
                }
                let pair = makeStressPair(tracker: tracker, peerIP: peerIP, dropServerFinalWrite: true)
                activeConnections.append(pair)
                let offerOutcome = await driveClientSessionToOffer(pair: pair, transport: transport, record: activeRec, clock: clock, seed: rng.next())
                guard offerOutcome == .offerSent,
                      await waitUntil(maxYields: 250, { await listener.pendingTicketCount >= 1 }),
                      let held = ledger.latestLiveTicket()
                else {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 5 subcase 3 did not reach held Offer ticket (driverOutcome=\(offerOutcome))")
                }
                let res = await listener.commitAnswer(
                    linkID: held.linkID,
                    ticket: held.ticket,
                    session: held.session,
                    sdp: Data("v=0\r\ns=drop-ans\r\n".utf8)
                ) { ctx in
                    ledger.recordCommitClosure(ticket: ctx.ticket)
                    return .commit
                }
                if case .success = res {
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Expected final Answer write drop to return failure, got .success")
                }
            }
            exercisedScenario = 5

        case 6:
            // Client staggered-connect network errors on VirtualSignalingClock:
            // ECONNREFUSED vs transient EHOSTUNREACH/ENETUNREACH/ENETDOWN/EADDRNOTAVAIL/ETIMEDOUT,
            // vanished-interface ENXIO, socket creation throws, missing Tailscale address recovery
            // at 1.0/1.9/2.3s, async descriptor close confirmation, and <=3 really-open sockets invariant.
            if let clientFailure = await runClientNetworkErrorInterleaving(&rng, config: config, diag: diag) {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Client network error invariant violated: \(clientFailure)")
            }
            exercisedScenario = 6

        case 7:
            // Race: `executor.stop()` OR runtime failure while `transport.start()` is suspended,
            // followed by `transport.start()` completing with `.success(())` (opening its socket).
            // Startup completion MUST discard silently (never publish `.listening`) and close its socket.
            allowedPeers = Set(peerIPs)
            await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
            let startPort: UInt16 = (currentPort == basePort) ? (basePort + 1) : basePort
            currentPort = startPort
            let gate = StressGate()
            diag.addProvider("s7.gate") { gate.debugState() }
            diag.recordStep("s7:start(port=\(startPort))")
            listenerFactory.armNextStartGate(gate, succeedEvenIfStopped: true)
            let startToken = nextToken
            nextToken &+= 1
            let startTask = Task(priority: config.innerPriority(for: 7)) {
                let res = await listener.reconcile(token: startToken, port: startPort)
                gate.cancelWaitIfNeverEntered()
                return res
            }

            let s7Entered = await diag.withWait("s7.waitUntilEntered", detail: { gate.debugState() }) {
                await gate.waitUntilEntered()
            }
            diag.recordStep("s7:entered=\(s7Entered)")
            guard s7Entered, let startingTransport = listenerFactory.latestCreatedListener() else {
                gate.release()
                _ = await startTask.value
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Scenario 7 did not reach transport.start() gate")
            }

            let useRuntimeFailure = (rng.next() & 1) == 0
            if useRuntimeFailure {
                let failedBefore = listenerFailedCount.withLock { $0 }
                startingTransport.injectRuntimeFailure("ENETDOWN-during-start")
                let observed = await waitUntil(maxYields: 300) {
                    listenerFailedCount.withLock { $0 } > failedBefore
                }
                if !observed {
                    gate.release()
                    _ = await startTask.value
                    await cleanupAfterInterleaving(
                        listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                        idProvider: idProvider, listenerFactory: listenerFactory,
                        backgroundTasks: backgroundTasks, activeConnections: activeConnections
                    )
                    return .failed("Scenario 7 runtime failure during start did not notify onListenerFailed")
                }
            } else {
                await executor.stop(
                    invalidateIdentity: (rng.next() & 1) == 0,
                    notifyTicketCancellation: (rng.next() & 1) == 0
                )
                if (rng.next() & 1) == 0 {
                    await settleListenerTasks()
                }
            }

            diag.recordStep("s7:release")
            gate.release()
            let (returnedState, _) = await diag.withWait("s7.awaitStartTask", detail: { gate.debugState() }) {
                await startTask.value
            }
            await settleListenerTasks()

            let publishedListening = stateTokenTracker.withLock { $0.listeningTokens.contains(startToken) }
            let afterState = await listener.currentState
            let stillOpen = startingTransport.isDescriptorOpen
            let isReturnedListening: Bool = {
                if case .listening = returnedState { return true }
                return false
            }()
            let isAfterListening: Bool = {
                if case .listening = afterState { return true }
                return false
            }()
            if publishedListening || isReturnedListening || isAfterListening || stillOpen {
                await cleanupAfterInterleaving(
                    listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                    idProvider: idProvider, listenerFactory: listenerFactory,
                    backgroundTasks: backgroundTasks, activeConnections: activeConnections
                )
                return .failed("Startup interruption invariant violated (runtimeFailure=\(useRuntimeFailure)): publishedListening=\(publishedListening) returned=\(returnedState) after=\(afterState) descriptorOpen=\(stillOpen)")
            }
            exercisedScenario = 7

        default:
            // Mixed random multi-step interleaving of connect, pair, offer, answer, reject,
            // disconnect, eviction, revocation, replacement, reconcile, stop, restart!
            exercisedScenario = 8
        }

        // Run 2..5 randomized follow-up operations covering all 11 operation types!
        let opCount = 2 + Int(rng.next() % 4)
        for opIdx in 0..<opCount {
            let op = Int(rng.next() % 11)
            opTrace.append("op\(opIdx)=\(op)")
            diag.recordStep("op\(opIdx)=\(op)")
            switch op {
            case 0: // connect (unframed or abrupt EOF / quota pressure)
                if let transport = listenerFactory.latestActiveListener() {
                    let ip = peerIPs[Int(rng.next() % UInt64(peerIPs.count))]
                    let pair = makeStressPair(tracker: tracker, peerIP: ip)
                    activeConnections.append(pair)
                    transport.accept(pair.server)
                    if (rng.next() & 1) == 0 {
                        pair.client.close()
                    }
                }

            case 1: // pair step (full pairing or issue/cancel code)
                if (rng.next() % 3) == 0 {
                    await executor.cancelPairingCode()
                    activePairingCode = nil
                } else if let transport = listenerFactory.latestActiveListener(),
                          let peerIP = allowedPeers.first
                {
                    let code = makeDeterministicPairingCode(&rng)
                    activePairingCode = code
                    _ = try? await executor.issuePairingCode(explicitCode: code)
                    let pair = makeStressPair(tracker: tracker, peerIP: peerIP)
                    activeConnections.append(pair)
                    let pairOutcome = await driveClientPairingReturningOutcome(
                        pair: pair,
                        transport: transport,
                        deviceID: deviceIDs[Int(rng.next() % UInt64(deviceIDs.count))],
                        code: code,
                        port: currentPort,
                        clock: clock
                    )
                    switch pairOutcome {
                    case .completed(let paired):
                        if let serverActive = try? serverStore.load().active.first {
                            knownRecords[serverActive.revision] = serverActive
                        } else {
                            knownRecords[paired.revision] = paired
                        }
                    case .expectedRejected, .closedByPeer:
                        break
                    case .timedOut(let step):
                        await cleanupAfterInterleaving(
                            listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                            idProvider: idProvider, listenerFactory: listenerFactory,
                            backgroundTasks: backgroundTasks, activeConnections: activeConnections
                        )
                        return .failed("Follow-up op 1 pairing timed out at \(step) (pair=\(pair.debugState()))")
                    case .protocolFailure(let step, let detail):
                        await cleanupAfterInterleaving(
                            listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                            idProvider: idProvider, listenerFactory: listenerFactory,
                            backgroundTasks: backgroundTasks, activeConnections: activeConnections
                        )
                        return .failed("Follow-up op 1 pairing protocol failure at \(step): \(detail)")
                    }
                }

            case 2: // offer
                if let transport = listenerFactory.latestActiveListener(),
                   let activeRec = activePeerRecord(from: serverStore, known: knownRecords),
                   let peerIP = allowedPeers.first
                {
                    let pair = makeStressPair(tracker: tracker, peerIP: peerIP, holdServerFinalWrite: (rng.next() % 4 == 0))
                    activeConnections.append(pair)
                    diag.addProvider("op\(opIdx).pair") { pair.debugState() }
                    let offerSeed = rng.next()
                    let opOutcomeBox = OSAllocatedUnfairLock(initialState: Optional<StressOfferDriverOutcome>.none)
                    let t = Task(priority: config.innerPriority(for: opIdx)) {
                        let outcome = await driveClientSessionToOffer(
                            pair: pair,
                            transport: transport,
                            record: activeRec,
                            clock: clock,
                            seed: offerSeed
                        )
                        opOutcomeBox.withLock { $0 = outcome }
                    }
                    backgroundTasks.append(t)
                    await diag.withWait("op\(opIdx).awaitOffer", detail: { pair.debugState() }) {
                        await t.value
                    }
                    if let opOutcome = opOutcomeBox.withLock({ $0 }) {
                        switch opOutcome {
                        case .offerSent, .expectedRejectedBeforeOffer, .closedBeforeOffer:
                            break
                        case .timedOut(let step):
                            await cleanupAfterInterleaving(
                                listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                idProvider: idProvider, listenerFactory: listenerFactory,
                                backgroundTasks: backgroundTasks, activeConnections: activeConnections
                            )
                            return .failed("Follow-up op 2 offer timed out at \(step) (pair=\(pair.debugState()))")
                        case .protocolFailure(let step, let detail):
                            await cleanupAfterInterleaving(
                                listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                                idProvider: idProvider, listenerFactory: listenerFactory,
                                backgroundTasks: backgroundTasks, activeConnections: activeConnections
                            )
                            return .failed("Follow-up op 2 offer protocol failure at \(step): \(detail)")
                        }
                    }
                }

            case 3: // answer / reject / cancelTicket on any live ticket (or stale ticket!)
                if let target = ledger.pickAnyTicket(&rng) {
                    let choice = Int(rng.next() % 4)
                    switch choice {
                    case 0:
                        // Spawn commitAnswer asynchronously so held final writes can race with
                        // subsequent revoke/replace/evict/stop operations without self-deadlocking!
                        let commitTask = Task {
                            _ = await listener.commitAnswer(
                                linkID: target.linkID,
                                ticket: target.ticket,
                                session: target.session,
                                sdp: Data("v=0\r\ns=stress-ans\r\n".utf8)
                            ) { ctx in
                                ledger.recordCommitClosure(ticket: ctx.ticket)
                                return .commit
                            }
                        }
                        backgroundTasks.append(commitTask)
                        await Task.yield()
                    case 1:
                        let refuseTask = Task {
                            _ = await listener.commitAnswer(
                                linkID: target.linkID,
                                ticket: target.ticket,
                                session: target.session,
                                sdp: Data("v=0\r\ns=stress-ref\r\n".utf8)
                            ) { ctx in
                                ledger.recordCommitClosure(ticket: ctx.ticket)
                                return .refuse(reply: .busy, failure: .busy)
                            }
                        }
                        backgroundTasks.append(refuseTask)
                        await Task.yield()
                    case 2:
                        let replies: [NonAnswerReply] = [.busy, .noCandidate, .internalError, .notRecognised, .close]
                        let chosen = replies[Int(rng.next() % UInt64(replies.count))]
                        let rejectTask = Task {
                            _ = await listener.reject(
                                linkID: target.linkID,
                                ticket: target.ticket,
                                session: target.session,
                                reply: chosen
                            )
                        }
                        backgroundTasks.append(rejectTask)
                        await Task.yield()
                    default:
                        if await listener.cancelTicket(target.ticket) {
                            ledger.recordReceiverCancelled(ticket: target.ticket)
                        }
                    }
                }

            case 4: // disconnect
                if !activeConnections.isEmpty {
                    let pair = activeConnections[Int(rng.next() % UInt64(activeConnections.count))]
                    pair.client.close()
                }

            case 5: // eviction
                let ip = peerIPs[Int(rng.next() % UInt64(peerIPs.count))]
                if (rng.next() & 1) == 0 {
                    await executor.evictPeer(ip)
                    allowedPeers.remove(ip)
                    await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                } else {
                    allowedPeers.remove(ip)
                    await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                    _ = await listener.reconcile(token: nextToken, port: currentPort)
                    nextToken &+= 1
                }

            case 6: // revocation
                if let rev = (try? await executor.credentialSummary().activeRevision) ?? knownRecords.keys.first {
                    _ = try? await executor.revokeDevice(revision: rev)
                }

            case 7: // replacement
                let fresh = makeFreshRecord(&rng)
                if let freshRev = try? await executor.replaceCredential(id: fresh.id, name: fresh.name, key: fresh.key) {
                    if !seenRevisions.insert(freshRev).inserted {
                        await cleanupAfterInterleaving(
                            listener: listener, executor: executor, stressCodec: stressCodec, proxy: proxy,
                            idProvider: idProvider, listenerFactory: listenerFactory,
                            backgroundTasks: backgroundTasks, activeConnections: activeConnections
                        )
                        return .failed("Revision reuse violated in follow-up op 7: \(freshRev)")
                    }
                    knownRecords[freshRev] = PeerRecord(id: fresh.id, revision: freshRev, name: fresh.name, key: fresh.key, endpoint: nil)!
                }

            case 8: // reconcile (same port, new port, or identity failure)
                let mode = Int(rng.next() % 3)
                switch mode {
                case 0:
                    allowedPeers = Set(peerIPs)
                    await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                    _ = await listener.reconcile(token: nextToken, port: currentPort)
                case 1:
                    currentPort = basePort + UInt16(rng.next() % 4)
                    allowedPeers = Set(peerIPs)
                    await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                    _ = await listener.reconcile(token: nextToken, port: currentPort)
                default:
                    await idProvider.setDefault(.failure(TailscaleIdentityError.notRunning("stress-offline")))
                    _ = await listener.reconcile(token: nextToken, port: currentPort)
                }
                nextToken &+= 1

            case 9: // stop
                if (rng.next() & 1) == 0 {
                    await listener.stop(token: nextToken)
                    nextToken &+= 1
                } else {
                    await executor.stop(invalidateIdentity: true, notifyTicketCancellation: true)
                }

            default: // restart
                allowedPeers = Set(peerIPs)
                await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
                currentPort = basePort + UInt16(rng.next() % 3)
                _ = await listener.reconcile(token: nextToken, port: currentPort)
                nextToken &+= 1
            }
        }

        // Wait for any background tasks spawned during the scenario before checking end-of-interleaving invariants.
        // Release held final writes FIRST so any in-flight commitAnswer/reject write waiter completes cleanly!
        diag.recordStep("drain:releaseGates(bg=\(backgroundTasks.count),conns=\(activeConnections.count))")
        stressCodec.releaseAllGates()
        await proxy.releaseAllGates()
        await idProvider.releaseAllGates()
        listenerFactory.releaseAllGates()
        for p in activeConnections {
            p.server.releaseHeldFinalWriteIfAny()
        }
        for (bgIdx, t) in backgroundTasks.enumerated() {
            await diag.withWait("drain.bgTask[\(bgIdx)]") {
                await t.value
            }
        }

        // Let any asynchronous authority-stopped handler settle before inspecting final listener state.
        diag.recordStep("drain:settleListenerTasks")
        await settleListenerTasks()

        // INVARIANT 3: A listener that says `.listening` MUST accept a connection!
        let currentState = await listener.currentState
        if case .listening(let listenAddr, let listenIdx, let listenPort) = currentState {
            guard listenAddr == serverIP, listenIdx == serverIndex else {
                await cleanupAfterInterleaving(
                    listener: listener,
                    executor: executor,
                    stressCodec: stressCodec,
                    proxy: proxy,
                    idProvider: idProvider,
                    listenerFactory: listenerFactory,
                    backgroundTasks: [],
                    activeConnections: activeConnections
                )
                return .failed("Invariant 3 violated: listening state target mismatch \(currentState)")
            }
            guard let liveTransport = listenerFactory.latestActiveListener(forPort: listenPort),
                  !liveTransport.isStopped
            else {
                await cleanupAfterInterleaving(
                    listener: listener,
                    executor: executor,
                    stressCodec: stressCodec,
                    proxy: proxy,
                    idProvider: idProvider,
                    listenerFactory: listenerFactory,
                    backgroundTasks: [],
                    activeConnections: activeConnections
                )
                return .failed("Invariant 3 violated: listener reports .listening(\(listenPort)) with no active unstopped transport")
            }

            // Ensure at least one allowed peer exists to probe acceptance (if all peers were evicted,
            // refresh allowed peers via a non-rebind reconcile or probe with an allowed peer).
            if let probeIP = allowedPeers.first {
                // Close prior test connections and wait for their per-source quota slots to drain
                // before probing whether the `.listening` listener accepts a fresh connection.
                for p in activeConnections {
                    p.client.close()
                }
                _ = await waitUntil(maxYields: 500) {
                    await listener.pendingConnectionCount == 0
                }

                let probePair = makeStressPair(tracker: tracker, peerIP: probeIP)
                activeConnections.append(probePair)
                diag.addProvider("inv3.probePair") { probePair.debugState() }
                diag.recordStep("inv3:probeAccept")
                liveTransport.accept(probePair.server)

                // Send a valid Hello frame and verify the listener accepted and responded (Challenge or RejectPlain)!
                let helloBody = makeHelloFrame(deviceID: deviceIDs[0], seed: rng.next())
                _ = await diag.withWait("inv3.probeWrite", detail: { probePair.debugState() }) {
                    await probePair.client.writeFrame(helloBody, isFinal: false, timeoutMs: 10_000)
                }
                let reply = await diag.withWait("inv3.probeRead", detail: { probePair.debugState() }) {
                    await probePair.client.readFrame(timeoutMs: 10_000)
                }
                probePair.client.close()

                switch reply {
                case .success(let frame)
                    where frame.rawType == FrameType.challenge.rawValue
                        || frame.rawType == FrameType.rejectPlain.rawValue:
                    break
                default:
                    let pc = await listener.pendingConnectionCount
                    let pt = await listener.pendingTicketCount
                    let bValid = await listener.isBoundaryValid(LinkBoundary(local: serverIP, remote: probeIP, index: serverIndex))
                    let authID = await proxy.currentInstalledIdentity()
                    let transportWasStopped = liveTransport.isStopped
                    let transportsSnapshot = listenerFactory.debugSummary()
                    let probeWasClosed = probePair.server.isClosedSnapshot
                    await cleanupAfterInterleaving(
                        listener: listener,
                        executor: executor,
                        stressCodec: stressCodec,
                        proxy: proxy,
                        idProvider: idProvider,
                        listenerFactory: listenerFactory,
                        backgroundTasks: [],
                        activeConnections: activeConnections
                    )
                    return .failed("Invariant 3 violated: listener reporting \(currentState) failed to accept probe connection (got \(reply); trace=\(opTrace.joined(separator: ",")) probeIP=\(probeIP) allowedPeers=\(allowedPeers) pendingConns=\(pc) pendingTickets=\(pt) boundaryValid=\(bValid) authPeers=\(String(describing: authID?.peerAddresses)) transportStopped=\(transportWasStopped) allTransports=\(transportsSnapshot) probeServerClosed=\(probeWasClosed))")
                }
            }
        }

        // INVARIANT 4: Stop everything and verify ALL descriptors, slots, tickets, and exchanges are returned!
        diag.recordStep("inv4:cleanup")
        await diag.withWait("inv4.cleanup") {
            await cleanupAfterInterleaving(
                listener: listener,
                executor: executor,
                stressCodec: stressCodec,
                proxy: proxy,
                idProvider: idProvider,
                listenerFactory: listenerFactory,
                backgroundTasks: [],
                activeConnections: activeConnections
            )
        }

        let settled = await waitUntil(maxYields: 500) {
            let pendingConns = await listener.pendingConnectionCount
            let pendingTix = await listener.pendingTicketCount
            let openEx = await executor.registeredOpenExchangeCount
            let pairEx = await executor.registeredPairingExchangeCount
            let activePair = await executor.activePairingExchangeID
            return pendingConns == 0
                && pendingTix == 0
                && openEx == 0
                && pairEx == 0
                && activePair == nil
                && tracker.openConnectionCount == 0
                && tracker.openListenerCount == 0
        }

        // INVARIANT 1: No event for a dead ticket!
        if let ledgerViolation = ledger.firstViolation {
            return .failed("Invariant 1 violated: \(ledgerViolation)")
        }

        // INVARIANT 5: Monotonic reconcile state reporting (no superseded reconcile reported late)!
        if let tokenViolation = stateTokenTracker.withLock({ $0.violation }) {
            return .failed("Reconcile token monotonicity violated: \(tokenViolation)")
        }

        if !settled {
            let st = await listener.currentState
            let pc = await listener.pendingConnectionCount
            let pt = await listener.pendingTicketCount
            let oe = await executor.registeredOpenExchangeCount
            let pe = await executor.registeredPairingExchangeCount
            let ap = await executor.activePairingExchangeID
            return .failed("Invariant 4 violated after stop: state=\(st) pendingConns=\(pc) pendingTickets=\(pt) openEx=\(oe) pairEx=\(pe) activePair=\(String(describing: ap)) openDesc=\(tracker.openConnectionCount) openListeners=\(tracker.openListenerCount)")
        }

        let stoppedState = await listener.currentState
        if stoppedState != .stopped {
            return .failed("Invariant 4 violated: expected .stopped after stop, got \(stoppedState)")
        }

        guard let exercisedScenario else {
            return .failed("Selected scenario \(scenario) was not exercised")
        }
        _ = activePairingCode
        return .passed(scenario: exercisedScenario)
    }

    // MARK: - Helpers

    private static func ensureListening(
        _ listener: SignalingListener,
        token: inout UInt64,
        port: UInt16,
        idProvider: StressIdentityProvider,
        allowedPeers: inout Set<String>
    ) async -> Bool {
        if allowedPeers.isEmpty {
            allowedPeers = Set(peerIPs)
            await idProvider.setDefault(.success(TailscaleIdentity(selfAddress: serverIP, peerAddresses: allowedPeers)!))
        }
        if case .listening(_, _, let p) = await listener.currentState, p == port {
            return true
        }
        let (st, _) = await listener.reconcile(token: token, port: port)
        token &+= 1
        if case .listening = st { return true }
        return false
    }

    private static func cleanupAfterInterleaving(
        listener: SignalingListener,
        executor: CoreCredentialExecutor,
        stressCodec: StressControlledServerCodec,
        proxy: StressAuthorityProxy,
        idProvider: StressIdentityProvider,
        listenerFactory: StressTransportListenerFactory,
        backgroundTasks: [Task<Void, Never>],
        activeConnections: [StressPair]
    ) async {
        stressCodec.releaseAllGates()
        await proxy.releaseAllGates()
        await idProvider.releaseAllGates()
        listenerFactory.releaseAllGates()
        for pair in activeConnections {
            pair.client.close()
            pair.server.close()
        }
        await listener.stop()
        await executor.stop(invalidateIdentity: true, notifyTicketCancellation: false)
        for t in backgroundTasks {
            await t.value
        }
    }

    private static func settleListenerTasks() async {
        for _ in 0..<8 {
            await Task.yield()
        }
    }

    private static func waitUntil(
        maxYields: Int,
        wallTimeoutMs: UInt64 = 10_000,
        _ predicate: () async -> Bool
    ) async -> Bool {
        for _ in 0..<maxYields {
            if await predicate() {
                return true
            }
            await Task.yield()
        }
        let deadline = ContinuousClock.now + .milliseconds(Int64(clamping: wallTimeoutMs))
        while ContinuousClock.now < deadline {
            if await predicate() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await predicate()
    }

    private static func activePeerRecord(
        from store: InMemoryPairingStore,
        known: [UUID: PeerRecord]
    ) -> PeerRecord? {
        guard let active = try? store.load().active.first else { return nil }
        return known[active.revision] ?? active
    }

    private static func makeFreshRecord(_ rng: inout SplitMix64) -> PeerRecord {
        let rev = makeDeterministicUUID(&rng)
        let dev = deviceIDs[Int(rng.next() % UInt64(deviceIDs.count))]
        let key = makeDeterministicKey(seed: rng.next())
        return PeerRecord(id: dev, revision: rev, name: "iPadR", key: key, endpoint: nil)!
    }

    private static func makeDeterministicKey(seed: UInt64) -> Data {
        var r = SplitMix64(seed: seed)
        var bytes = [UInt8]()
        bytes.reserveCapacity(32)
        for _ in 0..<4 {
            var v = r.next()
            for _ in 0..<8 {
                bytes.append(UInt8(truncatingIfNeeded: v))
                v >>= 8
            }
        }
        return Data(bytes)
    }

    private static func makeDeterministicUUID(_ rng: inout SplitMix64) -> UUID {
        let a = rng.next()
        let b = rng.next()
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: a >> (i * 8))
            bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (i * 8))
        }
        // RFC 9562 UUIDv4 bits so SessionInitiator accepts it as a valid session ID.
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func makeDeterministicPairingCode(_ rng: inout SplitMix64) -> PairingCode {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var chars: [Character] = []
        chars.reserveCapacity(12)
        for _ in 0..<12 {
            chars.append(alphabet[Int(rng.next() % UInt64(alphabet.count))])
        }
        return try! PairingCode.parse(String(chars))
    }

    private static func makeHelloFrame(deviceID: DeviceID, seed: UInt64) -> WireFrame {
        var r = SplitMix64(seed: seed)
        var nonce = [UInt8](repeating: 0, count: 16)
        let a = r.next()
        let b = r.next()
        for i in 0..<8 {
            nonce[i] = UInt8(truncatingIfNeeded: a >> (i * 8))
            nonce[8 + i] = UInt8(truncatingIfNeeded: b >> (i * 8))
        }
        var body = Data()
        body.append(0x01)
        body.append(contentsOf: deviceID.bytes)
        body.append(contentsOf: nonce)
        return WireFrame(type: .hello, body: body)
    }

    private static func makeStressPair(
        tracker: StressDescriptorTracker,
        peerIP: String,
        dropClientFinalWrite: Bool = false,
        dropServerFinalWrite: Bool = false,
        holdServerFinalWrite: Bool = false
    ) -> StressPair {
        let clientBoundary = LinkBoundary(local: peerIP, remote: serverIP, index: clientIndex)
        let serverBoundary = LinkBoundary(local: serverIP, remote: peerIP, index: serverIndex)
        return StressPair(
            tracker: tracker,
            clientBoundary: clientBoundary,
            serverBoundary: serverBoundary,
            dropClientFinalWrite: dropClientFinalWrite,
            dropServerFinalWrite: dropServerFinalWrite,
            holdServerFinalWrite: holdServerFinalWrite
        )
    }

    private struct StressSocketCreateError: Error {}

    private static func runClientNetworkErrorInterleaving(
        _ rng: inout SplitMix64,
        config: StressRunConfiguration,
        diag: StressSequenceDiagnostics
    ) async -> String? {
        let clientAddr = LocalInterfaceAddress(name: "utun4", index: clientIndex, address: peerIPs[0])
        let boundary = LinkBoundary(local: peerIPs[0], remote: serverIP, index: clientIndex)
        let challenge = WireFrame(type: .challenge, body: Data(repeating: 0x55, count: 32))
        let clock = VirtualSignalingClock()

        let classifyVanishedInterfaceOutcome: @Sendable () -> SignalingConnectResult = {
            #if os(macOS)
            if let err = BSDSocketHelpers.bindSocketToInterface(
                -1,
                interfaceIndex: 999_999,
                expectedInterfaceName: "utun4"
            ) {
                return BSDSocketHelpers.isTransientInterfaceBindError(err)
                    ? .transient(connectStarted: false, failure: .unavailable)
                    : .boundaryViolation
            }
            return .boundaryViolation
            #else
            return .transient(connectStarted: false, failure: .unavailable)
            #endif
        }

        let mode = Int(rng.next() % 5)
        let asyncCloseDelayMs = UInt64(rng.next() % 9) // 0..8 virtual ms async descriptor close
        let recoverThresholds: [UInt64] = [1_000, 1_900, 2_300]
        let recoverAtMs = recoverThresholds[Int(rng.next() % UInt64(recoverThresholds.count))]
        let startMissingIface = (mode == 2 || mode == 4) && ((rng.next() % 3) == 0)
        let baseInterfaces = StubInterfaceProvider(startMissingIface ? [] : [clientAddr])
        let lastEmptyIfaceQueryMs = LockedBox<UInt64?>(nil)
        final class TrackingInterfaceProvider: LocalInterfaceProvider, @unchecked Sendable {
            let inner: StubInterfaceProvider
            let clock: VirtualSignalingClock
            let lastEmptyQueryMs: LockedBox<UInt64?>

            init(inner: StubInterfaceProvider, clock: VirtualSignalingClock, lastEmptyQueryMs: LockedBox<UInt64?>) {
                self.inner = inner
                self.clock = clock
                self.lastEmptyQueryMs = lastEmptyQueryMs
            }

            func ipv4Interfaces() -> [LocalInterfaceAddress] {
                let res = inner.ipv4Interfaces()
                if res.isEmpty {
                    let now = clock.nowMs()
                    lastEmptyQueryMs.withLock { prev in
                        if prev == nil || now >= prev! {
                            prev = now
                        }
                    }
                }
                return res
            }
        }
        let interfaces = TrackingInterfaceProvider(inner: baseInterfaces, clock: clock, lastEmptyQueryMs: lastEmptyIfaceQueryMs)
        if startMissingIface && mode == 2 {
            clock.schedule(at: recoverAtMs) {
                baseInterfaces.setInterfaces([clientAddr])
            }
        } else if startMissingIface && mode == 4 && (rng.next() & 1) == 0 {
            clock.schedule(at: recoverAtMs) {
                baseInterfaces.setInterfaces([clientAddr])
            }
        }

        let seed = rng.next()
        let planBox = OSAllocatedUnfairLock(initialState: SplitMix64(seed: seed))
        let startedCounts = OSAllocatedUnfairLock(initialState: (started: 0, refused: 0))
        let expectedSuccess = (mode == 2)

        let transport = VirtualNetworkTransport(clock: clock) { index, launchMs, onStart, onClose in
            let (roll, delayRoll, answerDelay) = planBox.withLock { r -> (UInt64, UInt64, UInt64) in
                (r.next(), r.next() % 120, 15 + (r.next() % 60))
            }

            switch mode {
            case 0:
                // All connects return explicit ECONNREFUSED (.refused).
                startedCounts.withLock { $0.started += 1; $0.refused += 1 }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: .afterDelayConnect(delayRoll, .refused),
                    clock: clock,
                    asyncCloseDelayMs: asyncCloseDelayMs,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )

            case 1:
                // Mixed network errors with no recovery: transient route/timeout errors, vanished
                // interface ENXIO, socket throws, and occasional ECONNREFUSED -> must NEVER report
                // `.boundaryViolation`, and must report `.unavailable` ONLY if >=3 started connects
                // were ALL refused; must keep <= 3 open.
                let kind = Int(roll % 6)
                if kind == 0 {
                    throw StressSocketCreateError()
                }
                let plan: VirtualConnectConnection.ConnectPlan
                switch kind {
                case 1:
                    startedCounts.withLock { $0.started += 1 }
                    plan = .afterDelayConnect(delayRoll, .transient(connectStarted: true, failure: .unavailable))
                case 2:
                    startedCounts.withLock { $0.started += 1 }
                    plan = .afterDelayConnect(delayRoll, .transient(connectStarted: true, failure: .timeout))
                case 3:
                    startedCounts.withLock { $0.started += 1 }
                    plan = .hangUntilClosed
                case 4:
                    plan = .immediateConnect(classifyVanishedInterfaceOutcome())
                default:
                    if index == 0 {
                        startedCounts.withLock { $0.started += 1 }
                        plan = .afterDelayConnect(delayRoll, .transient(connectStarted: true, failure: .unavailable))
                    } else {
                        startedCounts.withLock { $0.started += 1; $0.refused += 1 }
                        plan = .afterDelayConnect(delayRoll, .refused)
                    }
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: plan,
                    clock: clock,
                    asyncCloseDelayMs: asyncCloseDelayMs,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )

            case 2:
                // No route / transient error / vanished interface ENXIO / socket creation failure /
                // missing Tailscale address before `recoverAtMs` (1.0, 1.9, or 2.3 s), then server answers -> MUST SUCCEED.
                if launchMs < recoverAtMs {
                    let errKind = Int(roll % 4)
                    if errKind == 0 {
                        throw StressSocketCreateError()
                    } else if errKind == 1 {
                        startedCounts.withLock { $0.started += 1 }
                        return VirtualConnectConnection(
                            index: index,
                            remoteIPv4Hint: serverIP,
                            plan: .afterDelayConnect(min(delayRoll, 80), .transient(connectStarted: true, failure: .unavailable)),
                            clock: clock,
                            asyncCloseDelayMs: asyncCloseDelayMs,
                            onStartEntered: onStart,
                            onFirstClose: onClose
                        )
                    } else if errKind == 2 {
                        return VirtualConnectConnection(
                            index: index,
                            remoteIPv4Hint: serverIP,
                            plan: .immediateConnect(classifyVanishedInterfaceOutcome()),
                            clock: clock,
                            asyncCloseDelayMs: asyncCloseDelayMs,
                            onStartEntered: onStart,
                            onFirstClose: onClose
                        )
                    } else {
                        startedCounts.withLock { $0.started += 1 }
                        return VirtualConnectConnection(
                            index: index,
                            remoteIPv4Hint: serverIP,
                            plan: .hangUntilClosed,
                            clock: clock,
                            asyncCloseDelayMs: asyncCloseDelayMs,
                            onStartEntered: onStart,
                            onFirstClose: onClose
                        )
                    }
                }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: .afterDelayMs(answerDelay, .success(boundary)),
                    clock: clock,
                    incomingFrames: [(delayMs: 15, result: .success(challenge))],
                    asyncCloseDelayMs: asyncCloseDelayMs,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )

            case 3:
                // All hanging SYNs with async close delay (tests <=3 concurrent socket eviction invariant).
                startedCounts.withLock { $0.started += 1 }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: .hangUntilClosed,
                    clock: clock,
                    asyncCloseDelayMs: max(1, asyncCloseDelayMs),
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )

            default:
                // 2 explicit ECONNREFUSED + vanished-interface ENXIO / transient error / socket throw on #2+ -> NEVER `.refused`!
                if index < 2 {
                    startedCounts.withLock { $0.started += 1; $0.refused += 1 }
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: serverIP,
                        plan: .afterDelayConnect(min(delayRoll, 50), .refused),
                        clock: clock,
                        asyncCloseDelayMs: asyncCloseDelayMs,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                let errChoice = Int(roll % 3)
                if errChoice == 0 {
                    throw StressSocketCreateError()
                }
                if errChoice == 1 {
                    return VirtualConnectConnection(
                        index: index,
                        remoteIPv4Hint: serverIP,
                        plan: .immediateConnect(classifyVanishedInterfaceOutcome()),
                        clock: clock,
                        asyncCloseDelayMs: asyncCloseDelayMs,
                        onStartEntered: onStart,
                        onFirstClose: onClose
                    )
                }
                startedCounts.withLock { $0.started += 1 }
                return VirtualConnectConnection(
                    index: index,
                    remoteIPv4Hint: serverIP,
                    plan: .afterDelayConnect(min(delayRoll, 50), .transient(connectStarted: true, failure: .unavailable)),
                    clock: clock,
                    asyncCloseDelayMs: asyncCloseDelayMs,
                    onStartEntered: onStart,
                    onFirstClose: onClose
                )
            }
        }

        let client = SignalingClient(
            configuration: SignalingClientConfiguration(),
            interfaceProvider: interfaces,
            connectionFactory: transport,
            clock: clock
        )
        let entered = LockedBox(false)
        let done = LockedBox(false)
        let openCompletedAtMs = LockedBox<UInt64?>(nil)
        diag.recordStep("s6:start(mode=\(mode),recoverAt=\(recoverAtMs),missingIface=\(startMissingIface),asyncClose=\(asyncCloseDelayMs))")
        diag.addProvider("s6.virtualClock") { clock.debugWaitSnapshot() }
        diag.addProvider("s6.virtualTransport") { transport.debugWaitSnapshot() }
        diag.addProvider("s6.openTask") {
            let e = entered.withLockIfAvailable { String($0) } ?? "<LOCK_HELD>"
            let d = done.withLockIfAvailable { String($0) } ?? "<LOCK_HELD>"
            let c = openCompletedAtMs.withLockIfAvailable { String(describing: $0) } ?? "<LOCK_HELD>"
            return "entered=\(e),done=\(d),openCompletedAtMs=\(c)"
        }
        let openTask = Task(priority: config.innerPriority(for: 6)) {
            entered.withLock { $0 = true }
            diag.recordStep("s6:openTaskEntered(nowMs=\(clock.nowMs()))")
            let res = await client.openSession(
                host: serverIP,
                port: basePort,
                codec: FakeClientSessionCodec(clock: clock)
            )
            let completedMs = clock.nowMs()
            openCompletedAtMs.withLock { $0 = completedMs }
            done.withLock { $0 = true }
            diag.recordStep("s6:openTaskFinished(nowMs=\(completedMs))")
            return res
        }

        let openDeadlineMs = Timing.senderOpenTimeoutMs
        let lastStaggerRearmCutoffMs = openDeadlineMs - (Timing.senderConnectStaggerMs * 2)
        let noConnectTailCutoffMs = openDeadlineMs - Timing.senderConnectStaggerMs
        let pendingPostCloseLateLaunch = LockedBox(false)
        let readyToAdvance: @Sendable () -> Bool = {
            if done.value { return true }
            guard entered.value else { return false }

            // If a connection has just completed TCP connect or is registering `readFrame` timers,
            // never advance virtual time until `handleAttemptOutcome` closes a failed socket or
            // `readFrame` registers both delivery & timeout timers (or `openSession` finishes).
            if transport.hasAwaitingTransition {
                return false
            }

            let now = clock.nowMs()
            if now >= openDeadlineMs {
                // At the open deadline, `openSession` must unwind and set `done = true`
                // before `settle` returns (never advance past 3000 ms for async close timers).
                return false
            }

            let hasDeadlineSleep = clock.hasSleepWaiter(at: openDeadlineMs)
            if !hasDeadlineSleep {
                // Without the open deadline timer, only advance if a live winning connection is
                // actively awaiting virtual I/O (e.g. Challenge); otherwise wait for `done = true`.
                return transport.hasActiveIOWaiter
            }

            if transport.hasActiveCloseWaiter {
                if now >= lastStaggerRearmCutoffMs {
                    pendingPostCloseLateLaunch.withLock { $0 = true }
                }
                return true
            }

            if now < lastStaggerRearmCutoffMs {
                return clock.hasSleepWaiter(before: openDeadlineMs)
            }

            if now < noConnectTailCutoffMs {
                let wokeFromStagger = (clock.lastFiredSleepDueMs() == now)
                let wokeFromEvictClose = pendingPostCloseLateLaunch.value
                if wokeFromStagger || wokeFromEvictClose {
                    let madeAttempt = (transport.lastMakeAttemptMs ?? 0) >= now && transport.lastMakeAttemptMs != nil
                    let sawEmptyIface = (lastEmptyIfaceQueryMs.value ?? 0) >= now && lastEmptyIfaceQueryMs.value != nil
                    guard madeAttempt || sawEmptyIface else {
                        return false
                    }
                    if wokeFromEvictClose {
                        pendingPostCloseLateLaunch.withLock { $0 = false }
                    }
                }
            }

            return true
        }

        diag.recordStep("s6:clockRunStart")
        let clockSettled = await diag.withWait("s6.clockRun", detail: { "\(clock.debugWaitSnapshot()) | \(transport.debugWaitSnapshot())" }) {
            await clock.run(
                until: Timing.senderOpenTimeoutMs,
                pendingCount: { transport.pendingStarts },
                readyToAdvance: readyToAdvance,
                stopWhen: { done.value }
            )
        }
        let preCleanupNowMs = clock.nowMs()
        let didFinishBeforeCleanup = done.value
        diag.recordStep("s6:clockRunReturned(settled=\(clockSettled),nowMs=\(preCleanupNowMs),done=\(didFinishBeforeCleanup),entered=\(entered.value))")

        var verdictFailure: String?
        if !clockSettled {
            verdictFailure = "mode=\(mode) virtual clock readiness barrier expired at \(preCleanupNowMs)ms (done=\(didFinishBeforeCleanup), \(clock.debugWaitSnapshot()), \(transport.debugWaitSnapshot()))"
            client.close()
        } else if !didFinishBeforeCleanup {
            verdictFailure = "mode=\(mode) openSession did not complete by \(Timing.senderOpenTimeoutMs)ms deadline (nowMs=\(preCleanupNowMs), \(clock.debugWaitSnapshot()), \(transport.debugWaitSnapshot()))"
            client.close()
        }

        // If `openTask` failed to finish before cleanup, drive any remaining close timers only AFTER
        // recording `verdictFailure` so `openTask.value` can unwind cleanly without masking the failure.
        if !done.value {
            _ = await clock.run(
                until: clock.nowMs() &+ 100,
                pendingCount: { 0 },
                wallTimeoutMs: 15_000,
                stopWhen: { done.value }
            )
        }

        let res = await diag.withWait("s6.awaitOpenTask", detail: {
            "entered=\(entered.value),done=\(done.value) | \(clock.debugWaitSnapshot()) | \(transport.debugWaitSnapshot())"
        }) {
            await openTask.value
        }

        // Record the verdict strictly from virtual time captured at `openSession` completion,
        // BEFORE closing the winning channel or advancing virtual time for cleanup!
        if verdictFailure == nil {
            guard let completedAtMs = openCompletedAtMs.value else {
                verdictFailure = "mode=\(mode) missing completion timestamp for openSession (res=\(res))"
                return verdictFailure
            }
            if mode == 0 {
                if case .failure(.unavailable) = res, completedAtMs < Timing.senderOpenTimeoutMs {
                    // expected early refusal on 3/3 ECONNREFUSED
                } else {
                    verdictFailure = "mode=0 (all ECONNREFUSED) expected early .failure(.unavailable) before \(Timing.senderOpenTimeoutMs)ms, got \(res) at \(completedAtMs)ms"
                }
            } else if expectedSuccess {
                if case .success = res, completedAtMs < Timing.senderOpenTimeoutMs {
                    // expected success strictly before 3000 ms open deadline
                } else {
                    verdictFailure = "mode=2 (recoverAtMs=\(recoverAtMs), missingIface=\(startMissingIface)) expected .success before \(Timing.senderOpenTimeoutMs)ms, got \(res) at \(completedAtMs)ms"
                }
            } else {
                let counts = startedCounts.withLock { $0 }
                let allStartedRefused = counts.started >= 3 && counts.refused == counts.started
                if allStartedRefused {
                    if case .failure(.unavailable) = res, completedAtMs < Timing.senderOpenTimeoutMs {
                        // expected: >=3 really-started connects were ALL refused before deadline
                    } else {
                        verdictFailure = "mode=\(mode) expected early .failure(.unavailable) before \(Timing.senderOpenTimeoutMs)ms when all \(counts.started) started connects were refused, got \(res) at \(completedAtMs)ms"
                    }
                } else {
                    if case .failure(.timeout) = res, completedAtMs == Timing.senderOpenTimeoutMs {
                        // expected: transient errors / <3 started connects timed out at exact 3000 ms deadline
                    } else {
                        verdictFailure = "mode=\(mode) expected .failure(.timeout) at exact \(Timing.senderOpenTimeoutMs)ms deadline (started=\(counts.started), refused=\(counts.refused)), got \(res) at \(completedAtMs)ms"
                    }
                }
            }
        }

        // Cleanup ONLY after recording the verdict.
        if case .success(let channel) = res {
            await channel.close()
        }
        if transport.openCount > 0 {
            diag.recordStep("s6:drainOpen(openCount=\(transport.openCount))")
            let drained = await diag.withWait("s6.drainOpen", detail: { "\(clock.debugWaitSnapshot()) | \(transport.debugWaitSnapshot())" }) {
                await clock.run(
                    until: clock.nowMs() &+ 100,
                    pendingCount: { 0 },
                    readyToAdvance: { transport.openCount == 0 || clock.nextDueMs() != nil },
                    wallTimeoutMs: 15_000,
                    stopWhen: { transport.openCount == 0 }
                )
            }
            if !drained && verdictFailure == nil {
                verdictFailure = "mode=\(mode) cleanup drain failed to settle (openCount=\(transport.openCount))"
            }
        }
        diag.recordStep("s6:done")

        if let verdictFailure {
            return verdictFailure
        }
        if transport.maxConcurrentOpen > 3 {
            return "mode=\(mode) exceeded 3 open sockets: max=\(transport.maxConcurrentOpen) asyncCloseDelayMs=\(asyncCloseDelayMs)"
        }
        if transport.openCount != 0 {
            return "mode=\(mode) leaked sockets after close: openCount=\(transport.openCount)"
        }
        return nil
    }

    private static func driveClientSessionToOffer(
        pair: StressPair,
        transport: StressTransportListener,
        record: PeerRecord,
        clock: StressSignalingClock,
        seed: UInt64,
        ioTimeoutMs: UInt64 = 15_000
    ) async -> StressOfferDriverOutcome {
        var rng = SplitMix64(seed: seed)
        let pinned = PeerRecord(
            id: idR,
            revision: record.revision,
            name: "MacStress",
            key: record.key,
            endpoint: "\(serverIP):\(basePort)"
        )!
        var initiator = SessionInitiator(localID: record.id, pinnedPeer: pinned)
        transport.accept(pair.server)

        guard case .sendHello(let helloBytes, _) = try? initiator.start(nowMs: clock.nowMs()),
              let helloFrame = try? FrameCodec.decodeSingle(helloBytes, requireKnownType: true)
        else {
            pair.client.close()
            return .protocolFailure(step: "encodeHello", detail: "SessionInitiator.start failed")
        }
        switch await pair.client.writeFrame(helloFrame, isFinal: false, timeoutMs: ioTimeoutMs) {
        case .success:
            break
        case .failure(.timeout):
            pair.client.close()
            return .timedOut(step: "writeHello")
        case .failure(.cancelled):
            pair.client.close()
            return .closedBeforeOffer(step: "writeHello")
        case .failure(let err):
            pair.client.close()
            return .protocolFailure(step: "writeHello", detail: "\(err)")
        }

        let chalFrame: WireFrame
        switch await pair.client.readFrame(timeoutMs: ioTimeoutMs) {
        case .success(let frame):
            chalFrame = frame
        case .failure(.timeout):
            pair.client.close()
            return .timedOut(step: "readChallenge")
        case .failure(.cancelled):
            pair.client.close()
            return .closedBeforeOffer(step: "readChallenge")
        case .failure(let err):
            pair.client.close()
            return .protocolFailure(step: "readChallenge", detail: "\(err)")
        }

        if chalFrame.rawType == FrameType.rejectPlain.rawValue {
            pair.client.close()
            return .expectedRejectedBeforeOffer(reason: chalFrame.body.first)
        }
        switch initiator.receiveChallenge(chalFrame, nowMs: clock.nowMs()) {
        case .readyForOffer:
            break
        case .failed(let failure):
            pair.client.close()
            return .protocolFailure(step: "verifyChallenge", detail: "\(failure)")
        }

        let sessionID = makeDeterministicUUID(&rng)
        guard case .sendOffer(let offerBytes, _) = initiator.buildOffer(
            session: sessionID,
            sdp: Data("v=0\r\ns=stress\r\n".utf8),
            nowMs: clock.nowMs()
        ),
              let offerFrame = try? FrameCodec.decodeSingle(offerBytes, requireKnownType: true)
        else {
            pair.client.close()
            return .protocolFailure(step: "encodeOffer", detail: "SessionInitiator.buildOffer failed")
        }

        switch await pair.client.writeFrame(offerFrame, isFinal: false, timeoutMs: ioTimeoutMs) {
        case .success:
            // Leave connection open so Offer ticket stays held or completes with server reply/close.
            return .offerSent
        case .failure(.timeout):
            pair.client.close()
            return .timedOut(step: "writeOffer")
        case .failure(.cancelled):
            pair.client.close()
            return .closedBeforeOffer(step: "writeOffer")
        case .failure(let err):
            pair.client.close()
            return .protocolFailure(step: "writeOffer", detail: "\(err)")
        }
    }

    private static func driveClientPairingReturningOutcome(
        pair: StressPair,
        transport: StressTransportListener,
        deviceID: DeviceID,
        code: PairingCode,
        port: UInt16,
        clock: StressSignalingClock,
        ioTimeoutMs: UInt64 = 15_000
    ) async -> StressPairingDriverOutcome {
        let clientStore = InMemoryPairingStore()
        let endpoint = try! PairingEndpoint(host: serverIP, port: port)
        var initiator = PairingInitiator(
            localID: deviceID,
            localName: "iPadP",
            endpoint: endpoint,
            code: code,
            store: clientStore
        )
        transport.accept(pair.server)

        guard case .sendFrame(let initBytes, _) = initiator.start(nowMs: clock.nowMs()),
              let initFrame = try? FrameCodec.decodeSingle(initBytes, requireKnownType: true)
        else {
            pair.client.close()
            return .protocolFailure(step: "encodePairInit", detail: "PairingInitiator.start failed")
        }
        switch await pair.client.writeFrame(initFrame, isFinal: false, timeoutMs: ioTimeoutMs) {
        case .success: break
        case .failure(.timeout):
            pair.client.close()
            return .timedOut(step: "writePairInit")
        case .failure(.cancelled):
            pair.client.close()
            return .closedByPeer(step: "writePairInit")
        case .failure(let err):
            pair.client.close()
            return .protocolFailure(step: "writePairInit", detail: "\(err)")
        }

        let respFrame: WireFrame
        switch await pair.client.readFrame(timeoutMs: ioTimeoutMs) {
        case .success(let f):
            respFrame = f
        case .failure(.timeout):
            pair.client.close()
            return .timedOut(step: "readPairResp")
        case .failure(.cancelled):
            pair.client.close()
            return .closedByPeer(step: "readPairResp")
        case .failure(let err):
            pair.client.close()
            return .protocolFailure(step: "readPairResp", detail: "\(err)")
        }
        if respFrame.rawType == FrameType.pairReject.rawValue {
            pair.client.close()
            return .expectedRejected(step: "readPairResp", reason: respFrame.body.first)
        }
        guard case .sendFrame(let confirmIBytes, _) = initiator.receive(respFrame, nowMs: clock.nowMs()),
              let confirmIFrame = try? FrameCodec.decodeSingle(confirmIBytes, requireKnownType: true)
        else {
            pair.client.close()
            return .protocolFailure(step: "receivePairResp", detail: "unexpected frame \(respFrame.rawType)")
        }

        switch await pair.client.writeFrame(confirmIFrame, isFinal: false, timeoutMs: ioTimeoutMs) {
        case .success: break
        case .failure(.timeout):
            pair.client.close()
            return .timedOut(step: "writePairConfirmI")
        case .failure(.cancelled):
            pair.client.close()
            return .closedByPeer(step: "writePairConfirmI")
        case .failure(let err):
            pair.client.close()
            return .protocolFailure(step: "writePairConfirmI", detail: "\(err)")
        }

        let confirmRFrame: WireFrame
        switch await pair.client.readFrame(timeoutMs: ioTimeoutMs) {
        case .success(let f):
            confirmRFrame = f
        case .failure(.timeout):
            pair.client.close()
            return .timedOut(step: "readPairConfirmR")
        case .failure(.cancelled):
            pair.client.close()
            return .closedByPeer(step: "readPairConfirmR")
        case .failure(let err):
            pair.client.close()
            return .protocolFailure(step: "readPairConfirmR", detail: "\(err)")
        }
        if confirmRFrame.rawType == FrameType.pairReject.rawValue {
            pair.client.close()
            return .expectedRejected(step: "readPairConfirmR", reason: confirmRFrame.body.first)
        }
        guard case .completed(_, let doneBytes) = initiator.receive(confirmRFrame, nowMs: clock.nowMs()),
              let doneFrame = try? FrameCodec.decodeSingle(doneBytes, requireKnownType: true)
        else {
            pair.client.close()
            return .protocolFailure(step: "receivePairConfirmR", detail: "unexpected frame \(confirmRFrame.rawType)")
        }

        switch await pair.client.writeFrame(doneFrame, isFinal: true, timeoutMs: ioTimeoutMs) {
        case .success:
            break
        case .failure(.unavailable) where pair.dropClientFinalWrite:
            // Deliberately injected drop of PairDone to leave pending staged on the server.
            break
        case .failure(.timeout):
            pair.client.close()
            return .timedOut(step: "writePairDone")
        case .failure(.cancelled):
            pair.client.close()
            return .closedByPeer(step: "writePairDone")
        case .failure(let err):
            pair.client.close()
            return .protocolFailure(step: "writePairDone", detail: "\(err)")
        }

        // Wait for server EOF after PairDone processing (unless client dropped final write).
        if !pair.dropClientFinalWrite {
            switch await pair.client.readFrame(timeoutMs: ioTimeoutMs) {
            case .failure(.cancelled):
                break // Expected clean server EOF after PairDone or revocation
            case .failure(.timeout):
                pair.client.close()
                return .timedOut(step: "awaitServerEOF")
            case .success(let unexpected):
                pair.client.close()
                return .protocolFailure(step: "awaitServerEOF", detail: "unexpected frame \(unexpected.rawType)")
            case .failure(let err):
                pair.client.close()
                return .protocolFailure(step: "awaitServerEOF", detail: "\(err)")
            }
        }
        pair.client.close()
        guard let saved = try? clientStore.load().active.first,
              let rec = PeerRecord(id: deviceID, revision: saved.revision, name: "iPadP", key: saved.key, endpoint: nil)
        else {
            return .protocolFailure(step: "loadClientStore", detail: "missing locally committed record")
        }
        return .completed(rec)
    }
}

// MARK: - Deterministic PRNG & Zero-Sleep Stress Primitives

private struct SplitMix64: Sendable {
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
}

private final class StressSignalingClock: SignalingClock, Sendable {
    private let ms: OSAllocatedUnfairLock<UInt64>

    init(startMs: UInt64) {
        self.ms = OSAllocatedUnfairLock(initialState: startMs)
    }

    func nowMs() -> UInt64 {
        ms.withLock { $0 }
    }

    func sleep(untilMs deadlineMs: UInt64) async throws {
        try Task.checkCancellation()
        ms.withLock { if $0 < deadlineMs { $0 = deadlineMs } }
    }
}

private final class StressGate: Sendable {
    private struct State {
        var entered = false
        var released = false
        var abandoned = false
        var enterWaiter: CheckedContinuation<Bool, Never>?
        var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func enterAndPause() async {
        let enterW: CheckedContinuation<Bool, Never>? = state.withLock { s in
            s.entered = true
            let w = s.enterWaiter
            s.enterWaiter = nil
            return w
        }
        enterW?.resume(returning: true)

        await withCheckedContinuation { cont in
            let alreadyReleased = state.withLock { s -> Bool in
                if s.released { return true }
                s.releaseWaiters.append(cont)
                return false
            }
            if alreadyReleased {
                cont.resume()
            }
        }
    }

    func waitUntilEntered() async -> Bool {
        await withCheckedContinuation { cont in
            let immediate: Bool? = state.withLock { s in
                if s.entered { return true }
                if s.abandoned || s.released { return false }
                s.enterWaiter = cont
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
            }
        }
    }

    func waitUntilEntered(orDone: @Sendable () -> Bool) async -> Bool {
        for _ in 0..<250 {
            if state.withLock({ $0.entered }) {
                return true
            }
            if orDone() {
                return state.withLock { $0.entered }
            }
            await Task.yield()
        }
        return state.withLock { $0.entered }
    }

    func cancelWaitIfNeverEntered() {
        let enterW: CheckedContinuation<Bool, Never>? = state.withLock { s in
            guard !s.entered else { return nil }
            s.abandoned = true
            let w = s.enterWaiter
            s.enterWaiter = nil
            return w
        }
        enterW?.resume(returning: false)
    }

    func release() {
        let (enterW, releaseWs, didEnter): (CheckedContinuation<Bool, Never>?, [CheckedContinuation<Void, Never>], Bool) = state.withLock { s in
            s.released = true
            let ew = s.enterWaiter
            s.enterWaiter = nil
            let rws = s.releaseWaiters
            s.releaseWaiters.removeAll()
            return (ew, rws, s.entered)
        }
        enterW?.resume(returning: didEnter)
        for w in releaseWs {
            w.resume()
        }
    }

    func debugState() -> String {
        state.withLockIfAvailable { s in
            "StressGate(entered=\(s.entered),released=\(s.released),abandoned=\(s.abandoned),hasEnterWaiter=\(s.enterWaiter != nil),releaseWaiters=\(s.releaseWaiters.count))"
        } ?? "StressGate(<LOCK_HELD>)"
    }

    func withLockHeldForTesting(_ body: @Sendable () -> Void) {
        state.withLock { _ in
            body()
        }
    }
}

private final class StressSignal: Sendable {
    private struct State {
        var signaled = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.signaled = true
            let list = s.waiters
            s.waiters.removeAll()
            return list
        }
        for w in waiters { w.resume() }
    }

    func wait() async {
        await withCheckedContinuation { cont in
            let done = state.withLock { s -> Bool in
                if s.signaled { return true }
                s.waiters.append(cont)
                return false
            }
            if done { cont.resume() }
        }
    }

    func debugState() -> String {
        state.withLockIfAvailable { s in
            "StressSignal(signaled=\(s.signaled),waiters=\(s.waiters.count))"
        } ?? "StressSignal(<LOCK_HELD>)"
    }
}

private final class StressDescriptorTracker: Sendable {
    private struct Counts {
        var openConnections: Int = 0
        var openListeners: Int = 0
    }

    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    var openConnectionCount: Int { counts.withLock { $0.openConnections } }
    var openListenerCount: Int { counts.withLock { $0.openListeners } }

    func debugSummaryNonBlocking() -> String {
        counts.withLockIfAvailable { c in
            "openConns=\(c.openConnections),openListeners=\(c.openListeners)"
        } ?? "<LOCK_HELD>"
    }

    func connectionOpened() { counts.withLock { $0.openConnections += 1 } }
    func connectionClosed() { counts.withLock { $0.openConnections -= 1 } }
    func listenerOpened() { counts.withLock { $0.openListeners += 1 } }
    func listenerClosed() { counts.withLock { $0.openListeners -= 1 } }
}

/// Strictly validates Invariant 1 across every Offer, Cancellation, Reply, and Commit closure:
/// - `onOffer` must be the FIRST event for any ticket (never preceded by cancel/reply, never duplicated).
/// - At most ONE terminal event (`onTicketCancelled` OR `onReplied`) may ever fire for a ticket, and ONLY while `.live`.
/// - No event or commit closure may EVER fire for a dead ticket.
private final class StressTicketLedger: Sendable {
    struct TicketMeta {
        let linkID: UUID
        let ticket: UUID
        let session: UUID
        let revision: UUID
        let remoteIP: String
    }

    private enum TicketStatus: String {
        case live
        case cancelled
        case replied
        case receiverCancelled
    }

    private struct State {
        var statuses: [UUID: TicketStatus] = [:]
        var metas: [TicketMeta] = []
        var firstViolation: String?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var firstViolation: String? {
        state.withLock { $0.firstViolation }
    }

    func recordOffer(linkID: UUID, ticket: UUID, session: UUID, revision: UUID, remoteIP: String) {
        state.withLock { s in
            if let existing = s.statuses[ticket] {
                if s.firstViolation == nil {
                    s.firstViolation = "onOffer fired for ticket \(ticket) already in state \(existing.rawValue)"
                }
                return
            }
            s.statuses[ticket] = .live
            s.metas.append(TicketMeta(linkID: linkID, ticket: ticket, session: session, revision: revision, remoteIP: remoteIP))
        }
    }

    func recordCancelled(linkID: UUID, ticket: UUID) {
        state.withLock { s in
            guard let status = s.statuses[ticket] else {
                if s.firstViolation == nil {
                    s.firstViolation = "onTicketCancelled fired for unknown/unoffered ticket \(ticket) (link \(linkID))"
                }
                return
            }
            guard status == .live else {
                if s.firstViolation == nil {
                    s.firstViolation = "onTicketCancelled fired for dead ticket \(ticket) in state \(status.rawValue)"
                }
                return
            }
            s.statuses[ticket] = .cancelled
        }
    }

    func recordReplied(linkID: UUID, ticket: UUID) {
        state.withLock { s in
            guard let status = s.statuses[ticket] else {
                if s.firstViolation == nil {
                    s.firstViolation = "onReplied fired for unknown/unoffered ticket \(ticket) (link \(linkID))"
                }
                return
            }
            guard status == .live else {
                if s.firstViolation == nil {
                    s.firstViolation = "onReplied fired for dead ticket \(ticket) in state \(status.rawValue)"
                }
                return
            }
            s.statuses[ticket] = .replied
        }
    }

    func recordCommitClosure(ticket: UUID) {
        state.withLock { s in
            guard let status = s.statuses[ticket] else {
                if s.firstViolation == nil {
                    s.firstViolation = "commitAnswer closure ran for unknown ticket \(ticket)"
                }
                return
            }
            guard status == .live else {
                if s.firstViolation == nil {
                    s.firstViolation = "commitAnswer closure ran for dead ticket \(ticket) in state \(status.rawValue)"
                }
                return
            }
        }
    }

    func recordReceiverCancelled(ticket: UUID) {
        state.withLock { s in
            if s.statuses[ticket] == .live {
                s.statuses[ticket] = .receiverCancelled
            }
        }
    }

    func pickAnyTicket(_ rng: inout SplitMix64) -> TicketMeta? {
        let roll = rng.next()
        return state.withLock { s in
            guard !s.metas.isEmpty else { return nil }
            let idx = Int(roll % UInt64(s.metas.count))
            return s.metas[idx]
        }
    }

    func latestLiveTicket() -> TicketMeta? {
        state.withLock { s in
            s.metas.last { s.statuses[$0.ticket] == .live }
        }
    }
}

private final class StressPair: Sendable {
    let client: StressEndpointConnection
    let server: StressEndpointConnection
    let dropClientFinalWrite: Bool

    init(
        tracker: StressDescriptorTracker,
        clientBoundary: LinkBoundary,
        serverBoundary: LinkBoundary,
        dropClientFinalWrite: Bool,
        dropServerFinalWrite: Bool = false,
        holdServerFinalWrite: Bool
    ) {
        self.dropClientFinalWrite = dropClientFinalWrite
        let c = StressEndpointConnection(
            tracker: tracker,
            remoteIPv4Hint: clientBoundary.remoteAddress,
            boundary: clientBoundary,
            dropFinalWrite: dropClientFinalWrite,
            holdFinalWrite: false
        )
        let s = StressEndpointConnection(
            tracker: tracker,
            remoteIPv4Hint: serverBoundary.remoteAddress,
            boundary: serverBoundary,
            dropFinalWrite: dropServerFinalWrite,
            holdFinalWrite: holdServerFinalWrite
        )
        c.attachPeer(s)
        s.attachPeer(c)
        self.client = c
        self.server = s
    }

    func debugState() -> String {
        "client=\(client.debugState()) | server=\(server.debugState())"
    }
}

/// Zero-sleep in-memory framed connection with exact open/close descriptor accounting.
private final class StressEndpointConnection: SignalingConnection, @unchecked Sendable {
    let connectionID = UUID()
    let remoteIPv4Hint: String?
    private let tracker: StressDescriptorTracker
    private let boundary: LinkBoundary
    private let dropFinalWrite: Bool

    private struct State {
        weak var peer: StressEndpointConnection?
        var closed = false
        var holdFinalWrite: Bool
        var sawOfferFrame = false
        var incoming: [WireFrame] = []
        var peerClosed = false
        var nextReadToken: UInt64 = 0
        var activeReadToken: UInt64?
        var readWaiter: CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?
        var readTimer: DispatchSourceTimer?
        var watchHandler: (@Sendable (SignalFailure) -> Void)?
        var heldFinalWrite: (frame: WireFrame, completion: @Sendable (Result<Void, SignalFailure>) -> Void)?
        var onCloseCallbacks: [@Sendable () -> Void] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    var isClosedSnapshot: Bool { state.withLock { $0.closed } }

    func setOnClose(_ callback: @escaping @Sendable () -> Void) {
        let alreadyClosed = state.withLock { s -> Bool in
            if s.closed { return true }
            s.onCloseCallbacks.append(callback)
            return false
        }
        if alreadyClosed {
            callback()
        }
    }

    func debugState() -> String {
        state.withLockIfAvailable { s in
            "EP(closed=\(s.closed),peerClosed=\(s.peerClosed),inQ=\(s.incoming.count),sawOffer=\(s.sawOfferFrame),readWaiter=\(s.readWaiter != nil),watch=\(s.watchHandler != nil),holdFinal=\(s.holdFinalWrite),heldWrite=\(s.heldFinalWrite != nil))"
        } ?? "EP(<LOCK_HELD>)"
    }

    func withLockHeldForTesting(_ body: @Sendable () -> Void) {
        state.withLock { _ in
            body()
        }
    }

    init(
        tracker: StressDescriptorTracker,
        remoteIPv4Hint: String?,
        boundary: LinkBoundary,
        dropFinalWrite: Bool,
        holdFinalWrite: Bool
    ) {
        self.tracker = tracker
        self.remoteIPv4Hint = remoteIPv4Hint
        self.boundary = boundary
        self.dropFinalWrite = dropFinalWrite
        self.state = OSAllocatedUnfairLock(initialState: State(holdFinalWrite: holdFinalWrite))
        tracker.connectionOpened()
    }

    func attachPeer(_ peer: StressEndpointConnection) {
        state.withLock { $0.peer = peer }
    }

    func injectUnsolicitedFrameToPeer(_ frame: WireFrame) {
        let peer = state.withLock { $0.closed ? nil : $0.peer }
        peer?.deliver(frame: frame, isFinal: false)
    }

    func startAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> Result<LinkBoundary, SignalFailure> {
        state.withLock { $0.closed } ? .failure(.cancelled) : .success(boundary)
    }

    func connectAndResolveBoundary(
        timeoutMs: UInt64,
        interfaceProvider: any LocalInterfaceProvider
    ) async -> SignalingConnectResult {
        state.withLock { $0.closed } ? .cancelled(connectStarted: false) : .connected(boundary)
    }

    func readFrame(timeoutMs: UInt64) async -> Result<WireFrame, SignalFailure> {
        if let immediate: Result<WireFrame, SignalFailure> = state.withLock({ s in
            if s.closed || Task.isCancelled { return .failure(.cancelled) }
            if !s.incoming.isEmpty { return .success(s.incoming.removeFirst()) }
            if s.peerClosed { return .failure(.cancelled) }
            return nil
        }) {
            return immediate
        }

        let token: UInt64 = state.withLock { s in
            s.nextReadToken &+= 1
            return s.nextReadToken
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let (immediate, timer): (Result<WireFrame, SignalFailure>?, DispatchSourceTimer?) = state.withLock { s in
                    if s.closed || Task.isCancelled { return (.failure(.cancelled), nil) }
                    if !s.incoming.isEmpty { return (.success(s.incoming.removeFirst()), nil) }
                    if s.peerClosed { return (.failure(.cancelled), nil) }
                    s.activeReadToken = token
                    s.readWaiter = cont
                    let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                    t.schedule(deadline: .now() + .milliseconds(Int(min(timeoutMs, 86_400_000))))
                    t.setEventHandler { [weak self] in
                        self?.timeoutRead(token: token)
                    }
                    s.readTimer = t
                    return (nil, t)
                }
                if let immediate {
                    cont.resume(returning: immediate)
                } else {
                    timer?.resume()
                }
            }
        } onCancel: {
            self.cancelRead(token: token)
        }
    }

    private func timeoutRead(token: UInt64) {
        let (waiter, timer) = state.withLock { s -> (CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?, DispatchSourceTimer?) in
            guard s.activeReadToken == token else { return (nil, nil) }
            s.activeReadToken = nil
            let w = s.readWaiter
            s.readWaiter = nil
            let t = s.readTimer
            s.readTimer = nil
            return (w, t)
        }
        timer?.cancel()
        if waiter != nil {
            close()
        }
        waiter?.resume(returning: .failure(.timeout))
    }

    private func cancelRead(token: UInt64) {
        let (waiter, timer) = state.withLock { s -> (CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?, DispatchSourceTimer?) in
            guard s.activeReadToken == token else { return (nil, nil) }
            s.activeReadToken = nil
            let w = s.readWaiter
            s.readWaiter = nil
            let t = s.readTimer
            s.readTimer = nil
            return (w, t)
        }
        timer?.cancel()
        waiter?.resume(returning: .failure(.cancelled))
    }

    func writeFrame(_ frame: WireFrame, isFinal: Bool, timeoutMs: UInt64) async -> Result<Void, SignalFailure> {
        let waiter = EnqueuedWriteWaiter()
        return await withTaskCancellationHandler {
            enqueueWriteFrame(frame, isFinal: isFinal, timeoutMs: timeoutMs) { waiter.resolve($0) }
            return await waiter.wait()
        } onCancel: {
            self.close()
        }
    }

    func enqueueWriteFrame(
        _ frame: WireFrame,
        isFinal: Bool,
        timeoutMs: UInt64,
        completion: @escaping @Sendable (Result<Void, SignalFailure>) -> Void
    ) {
        if isFinal && dropFinalWrite {
            close()
            completion(.failure(.unavailable))
            return
        }
        let (peer, held): (StressEndpointConnection?, Bool) = state.withLock { s in
            s.watchHandler = nil
            if s.closed { return (nil, false) }
            // Only hold post-Offer final writes (`Answer`/`Reject`/`RejectPlain` replies), never
            // pre-Offer `Hello` rejections while the stress driver synchronously awaits Offer setup.
            if isFinal && s.holdFinalWrite && s.sawOfferFrame {
                s.heldFinalWrite = (frame, completion)
                return (s.peer, true)
            }
            return (s.peer, false)
        }
        if held { return }
        guard let peer else {
            completion(.failure(.cancelled))
            return
        }
        peer.deliver(frame: frame, isFinal: isFinal)
        completion(.success(()))
    }

    func releaseHeldFinalWriteIfAny() {
        let (peer, held) = state.withLock { s -> (StressEndpointConnection?, (WireFrame, @Sendable (Result<Void, SignalFailure>) -> Void)?) in
            s.holdFinalWrite = false
            let h = s.heldFinalWrite
            s.heldFinalWrite = nil
            return (s.closed ? nil : s.peer, h)
        }
        guard let held else { return }
        if let peer {
            peer.deliver(frame: held.0, isFinal: true)
            held.1(.success(()))
        } else {
            held.1(.failure(.cancelled))
        }
    }

    func startDisconnectWatch(onEvent: @escaping @Sendable (SignalFailure) -> Void) async -> SignalFailure? {
        let immediate: SignalFailure? = state.withLock { s in
            if s.closed { return .cancelled }
            if !s.incoming.isEmpty { return .malformed }
            if s.peerClosed { return .cancelled }
            s.watchHandler = onEvent
            return nil
        }
        if let immediate {
            close()
            return immediate
        }
        return nil
    }

    func checkLiveBeforeTicketTransfer() -> SignalFailure? {
        let immediate: SignalFailure? = state.withLock { s in
            if s.closed { return .cancelled }
            if !s.incoming.isEmpty { return .malformed }
            if s.peerClosed { return .cancelled }
            return nil
        }
        if let immediate {
            close()
            return immediate
        }
        return nil
    }

    func stopDisconnectWatch() {
        state.withLock { $0.watchHandler = nil }
    }

    func close() {
        let (didClose, waiter, readTimer, peer, held, closeCallbacks) = state.withLock { s -> (
            Bool,
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            DispatchSourceTimer?,
            StressEndpointConnection?,
            (@Sendable (Result<Void, SignalFailure>) -> Void)?,
            [@Sendable () -> Void]
        ) in
            if s.closed { return (false, nil, nil, nil, nil, []) }
            s.closed = true
            s.watchHandler = nil
            s.activeReadToken = nil
            let w = s.readWaiter
            s.readWaiter = nil
            let rt = s.readTimer
            s.readTimer = nil
            let h = s.heldFinalWrite?.completion
            s.heldFinalWrite = nil
            let cbs = s.onCloseCallbacks
            s.onCloseCallbacks.removeAll()
            return (true, w, rt, s.peer, h, cbs)
        }
        guard didClose else { return }
        readTimer?.cancel()
        tracker.connectionClosed()
        waiter?.resume(returning: .failure(.cancelled))
        held?(.failure(.cancelled))
        peer?.notifyPeerClosed()
        for cb in closeCallbacks { cb() }
    }

    func closeAndWaitForDescriptorClosed() async {
        close()
    }

    private func deliver(frame: WireFrame, isFinal: Bool) {
        let (waiter, readTimer, watcher) = state.withLock { s -> (
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            DispatchSourceTimer?,
            (@Sendable (SignalFailure) -> Void)?
        ) in
            if s.closed { return (nil, nil, nil) }
            if frame.rawType == FrameType.offer.rawValue {
                s.sawOfferFrame = true
            }
            if let w = s.readWaiter {
                s.readWaiter = nil
                s.activeReadToken = nil
                let rt = s.readTimer
                s.readTimer = nil
                if isFinal { s.peerClosed = true }
                return (w, rt, nil)
            }
            s.incoming.append(frame)
            if isFinal { s.peerClosed = true }
            if let wh = s.watchHandler {
                s.watchHandler = nil
                return (nil, nil, wh)
            }
            return (nil, nil, nil)
        }
        readTimer?.cancel()
        waiter?.resume(returning: .success(frame))
        watcher?(.malformed)
    }

    private func notifyPeerClosed() {
        let (waiter, readTimer, watcher) = state.withLock { s -> (
            CheckedContinuation<Result<WireFrame, SignalFailure>, Never>?,
            DispatchSourceTimer?,
            (@Sendable (SignalFailure) -> Void)?
        ) in
            s.peerClosed = true
            if s.closed { return (nil, nil, nil) }
            if let w = s.readWaiter, s.incoming.isEmpty {
                s.readWaiter = nil
                s.activeReadToken = nil
                let rt = s.readTimer
                s.readTimer = nil
                return (w, rt, nil)
            }
            if let wh = s.watchHandler {
                s.watchHandler = nil
                return (nil, nil, wh)
            }
            return (nil, nil, nil)
        }
        readTimer?.cancel()
        waiter?.resume(returning: .failure(.cancelled))
        watcher?(.cancelled)
    }
}

private final class StressTransportListener: SignalingTransportListener, @unchecked Sendable {
    let port: UInt16
    private let tracker: StressDescriptorTracker
    private let startGate: StressGate?
    private let succeedEvenIfStoppedDuringStart: Bool
    private let forcedBindError: SignalingBindError?

    private struct State {
        var started = false
        var stopped = false
        var descriptorOpen = false
        var onNewConnection: (@Sendable (any SignalingConnection) -> Void)?
        var onRuntimeFailure: (@Sendable (String) -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isStopped: Bool { state.withLock { $0.stopped } }
    var isDescriptorOpen: Bool { state.withLock { $0.descriptorOpen } }

    func debugSummaryNonBlocking(index: Int) -> String {
        state.withLockIfAvailable { s in
            "L\(index)(p=\(port),stopped=\(s.stopped))"
        } ?? "L\(index)(p=\(port),<LOCK_HELD>)"
    }

    init(
        port: UInt16,
        tracker: StressDescriptorTracker,
        startGate: StressGate?,
        succeedEvenIfStoppedDuringStart: Bool = false,
        forcedBindError: SignalingBindError? = nil
    ) {
        self.port = port
        self.tracker = tracker
        self.startGate = startGate
        self.succeedEvenIfStoppedDuringStart = succeedEvenIfStoppedDuringStart
        self.forcedBindError = forcedBindError
    }

    func start(
        onNewConnection: @escaping @Sendable (any SignalingConnection) -> Void,
        onRuntimeFailure: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, SignalingBindError> {
        state.withLock { s in
            if !s.stopped {
                s.onNewConnection = onNewConnection
                s.onRuntimeFailure = onRuntimeFailure
            }
        }
        if let startGate {
            await startGate.enterAndPause()
        }
        if let forcedBindError {
            return .failure(forcedBindError)
        }
        let ok = state.withLock { s -> Bool in
            guard !s.stopped || succeedEvenIfStoppedDuringStart else { return false }
            s.started = true
            s.descriptorOpen = true
            if !s.stopped {
                s.onNewConnection = onNewConnection
                s.onRuntimeFailure = onRuntimeFailure
            }
            return true
        }
        if ok {
            tracker.listenerOpened()
            return .success(())
        }
        return .failure(.failed("stopped before start completed"))
    }

    func stop() async {
        let needsClose = state.withLock { s -> Bool in
            s.stopped = true
            s.onNewConnection = nil
            s.onRuntimeFailure = nil
            if s.descriptorOpen {
                s.descriptorOpen = false
                return true
            }
            return false
        }
        if needsClose {
            tracker.listenerClosed()
        }
    }

    func injectRuntimeFailure(_ reason: String) {
        let handler = state.withLock { s -> (@Sendable (String) -> Void)? in
            guard !s.stopped else { return nil }
            let h = s.onRuntimeFailure
            s.onRuntimeFailure = nil
            return h
        }
        handler?(reason)
    }

    func accept(_ connection: any SignalingConnection) {
        let handler = state.withLock { s -> (@Sendable (any SignalingConnection) -> Void)? in
            guard s.started, !s.stopped else { return nil }
            return s.onNewConnection
        }
        if let handler {
            handler(connection)
        } else {
            connection.close()
        }
    }
}

private final class StressTransportListenerFactory: SignalingTransportListenerFactory, @unchecked Sendable {
    private let tracker: StressDescriptorTracker
    private struct State {
        var created: [StressTransportListener] = []
        var nextStartGate: StressGate?
        var nextStartSucceedEvenIfStopped = false
        var nextBindError: SignalingBindError?
        var armedGates: [StressGate] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(tracker: StressDescriptorTracker) {
        self.tracker = tracker
    }

    func armNextStartGate(_ gate: StressGate, succeedEvenIfStopped: Bool = false) {
        state.withLock { s in
            s.nextStartGate = gate
            s.nextStartSucceedEvenIfStopped = succeedEvenIfStopped
            s.armedGates.append(gate)
        }
    }

    func armNextBindError(_ error: SignalingBindError) {
        state.withLock { s in
            s.nextBindError = error
        }
    }

    func releaseAllGates() {
        let gates = state.withLock { s -> [StressGate] in
            s.nextStartGate = nil
            s.nextStartSucceedEvenIfStopped = false
            s.nextBindError = nil
            let list = s.armedGates
            s.armedGates.removeAll()
            return list
        }
        for g in gates { g.release() }
    }

    func makeListener(
        localAddress: String,
        interfaceName: String,
        interfaceIndex: UInt32,
        port: UInt16
    ) throws -> any SignalingTransportListener {
        let (gate, succeedEvenIfStopped, bindErr) = state.withLock { s -> (StressGate?, Bool, SignalingBindError?) in
            let g = s.nextStartGate
            let succ = s.nextStartSucceedEvenIfStopped
            s.nextStartGate = nil
            s.nextStartSucceedEvenIfStopped = false
            let e = s.nextBindError
            s.nextBindError = nil
            return (g, succ, e)
        }
        let listener = StressTransportListener(
            port: port,
            tracker: tracker,
            startGate: gate,
            succeedEvenIfStoppedDuringStart: succeedEvenIfStopped,
            forcedBindError: bindErr
        )
        state.withLock { $0.created.append(listener) }
        return listener
    }

    func latestCreatedListener() -> StressTransportListener? {
        state.withLock { $0.created.last }
    }

    func latestActiveListener(forPort port: UInt16? = nil) -> StressTransportListener? {
        state.withLock { s in
            s.created.last { l in
                !l.isStopped && (port == nil || l.port == port)
            }
        }
    }

    func debugSummary() -> String {
        guard let listeners = state.withLockIfAvailable({ $0.created }) else {
            return "Transports(<LOCK_HELD>)"
        }
        return listeners.enumerated().map { idx, l in
            l.debugSummaryNonBlocking(index: idx)
        }.joined(separator: ";")
    }
}

private actor StressIdentityProvider: TailscaleIdentityProvider {
    private var defaultResponse: Result<TailscaleIdentity, Error>
    private var nextGate: StressGate?
    private var allGates: [StressGate] = []

    init(initial: Result<TailscaleIdentity, Error>) {
        self.defaultResponse = initial
    }

    func setDefault(_ response: Result<TailscaleIdentity, Error>) {
        self.defaultResponse = response
    }

    func armNextCallGate(_ gate: StressGate) {
        nextGate = gate
        allGates.append(gate)
    }

    func releaseAllGates() {
        nextGate = nil
        let gates = allGates
        allGates.removeAll()
        for g in gates { g.release() }
    }

    func currentIdentity() async throws -> TailscaleIdentity {
        if let gate = nextGate {
            nextGate = nil
            await gate.enterAndPause()
        }
        return try defaultResponse.get()
    }
}

private actor StressAuthorityProxy: SignalingAdmissionAuthority {
    private let inner: CoreCredentialExecutor
    private var stopGate: StressGate?
    private var activateGate: StressGate?
    private var installIdentityGate: StressGate?
    private var installFailureGate: StressGate?
    private var isListenerActiveGate: StressGate?
    private var allGates: [StressGate] = []

    init(inner: CoreCredentialExecutor) {
        self.inner = inner
    }

    func armMarkListenerStoppedGate(_ gate: StressGate) {
        stopGate = gate
        allGates.append(gate)
    }

    func armActivateListenerGate(_ gate: StressGate) {
        activateGate = gate
        allGates.append(gate)
    }

    func armInstallIdentityGate(_ gate: StressGate) {
        installIdentityGate = gate
        allGates.append(gate)
    }

    func armInstallFailureGate(_ gate: StressGate) {
        installFailureGate = gate
        allGates.append(gate)
    }

    func armIsListenerActiveGate(_ gate: StressGate) {
        isListenerActiveGate = gate
        allGates.append(gate)
    }

    func releaseAllGates() {
        stopGate = nil
        activateGate = nil
        installIdentityGate = nil
        installFailureGate = nil
        isListenerActiveGate = nil
        let gates = allGates
        allGates.removeAll()
        for g in gates { g.release() }
    }

    var pendingTicketCount: Int {
        get async { await inner.pendingTicketCount }
    }

    var inFlightPeerRefreshSubscriberCount: Int {
        get async { await inner.inFlightPeerRefreshSubscriberCount }
    }

    func attachListenerHooks(_ hooks: AdmissionAuthorityListenerHooks?) async {
        await inner.attachListenerHooks(hooks)
    }

    func beginIdentityQuery(reconcileGeneration: UInt64?) async -> UInt64 {
        await inner.beginIdentityQuery(reconcileGeneration: reconcileGeneration)
    }

    func installReconcileIdentity(generation: UInt64, identity: TailscaleIdentity) async -> AdmissionIdentityInstallOutcome {
        let result = await inner.installReconcileIdentity(generation: generation, identity: identity)
        if let gate = installIdentityGate {
            installIdentityGate = nil
            await gate.enterAndPause()
        }
        return result
    }

    func installIdentityFailure(generation: UInt64) async -> AdmissionFailureInstallOutcome {
        let result = await inner.installIdentityFailure(generation: generation)
        if let gate = installFailureGate {
            installFailureGate = nil
            await gate.enterAndPause()
        }
        return result
    }

    func invalidateIdentityUnconditionally(reconcileGeneration: UInt64?) async {
        await inner.invalidateIdentityUnconditionally(reconcileGeneration: reconcileGeneration)
    }

    func activateListener(
        generation: UInt64,
        reconcileGeneration: UInt64?,
        target: SignalingBoundTarget
    ) async -> Bool {
        if let gate = activateGate {
            activateGate = nil
            await gate.enterAndPause()
        }
        return await inner.activateListener(
            generation: generation,
            reconcileGeneration: reconcileGeneration,
            target: target
        )
    }

    func markListenerStopped(
        newListenerGeneration: UInt64,
        reconcileGeneration: UInt64?,
        invalidateIdentity: Bool,
        notifyTicketCancellation: Bool
    ) async {
        if let gate = stopGate {
            stopGate = nil
            await gate.enterAndPause()
        }
        await inner.markListenerStopped(
            newListenerGeneration: newListenerGeneration,
            reconcileGeneration: reconcileGeneration,
            invalidateIdentity: invalidateIdentity,
            notifyTicketCancellation: notifyTicketCancellation
        )
    }

    func isListenerActive(generation: UInt64, target: SignalingBoundTarget) async -> Bool {
        let result = await inner.isListenerActive(generation: generation, target: target)
        if let gate = isListenerActiveGate {
            isListenerActiveGate = nil
            await gate.enterAndPause()
        }
        return result
    }

    func currentInstalledIdentity() async -> TailscaleIdentity? {
        await inner.currentInstalledIdentity()
    }

    func isBoundaryValid(_ boundary: LinkBoundary) async -> Bool {
        await inner.isBoundaryValid(boundary)
    }

    func isPeerCurrentlyAllowed(
        remoteIP: String,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64
    ) async -> Bool {
        await inner.isPeerCurrentlyAllowed(
            remoteIP: remoteIP,
            expectedTarget: expectedTarget,
            listenerGeneration: listenerGeneration
        )
    }

    func beginOrJoinPeerRefresh(
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64,
        timeoutMs: UInt64,
        provider: any TailscaleIdentityProvider
    ) async -> PeerRefreshBeginOutcome {
        await inner.beginOrJoinPeerRefresh(
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration,
            timeoutMs: timeoutMs,
            provider: provider
        )
    }

    func completePeerRefresh(
        generation: UInt64,
        result: Result<TailscaleIdentity, Error>,
        remoteIP: String,
        expectedSelfAddress: String,
        listenerGeneration: UInt64
    ) async -> PeerRefreshCompleteOutcome {
        await inner.completePeerRefresh(
            generation: generation,
            result: result,
            remoteIP: remoteIP,
            expectedSelfAddress: expectedSelfAddress,
            listenerGeneration: listenerGeneration
        )
    }

    func registerFallbackOfferTicket(
        linkID: UUID,
        ticket: UUID,
        offer: VerifiedOffer,
        exchangeID: UUID,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        connection: any SignalingConnection,
        watchState: OfferWatchStateBox,
        exchange: any ServerSignalingExchange
    ) async -> Bool {
        await inner.registerFallbackOfferTicket(
            linkID: linkID,
            ticket: ticket,
            offer: offer,
            exchangeID: exchangeID,
            boundary: boundary,
            expectedTarget: expectedTarget,
            listenerGeneration: listenerGeneration,
            connection: connection,
            watchState: watchState,
            exchange: exchange
        )
    }

    func commitAnswer(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        sdp: Data,
        frameWaitTimeoutMs: UInt64,
        commit: @Sendable (AnswerCommitContext) -> AnswerCommitDecision
    ) async -> AuthorityReplyCommitOutcome {
        await inner.commitAnswer(
            linkID: linkID,
            ticket: ticket,
            session: session,
            sdp: sdp,
            frameWaitTimeoutMs: frameWaitTimeoutMs,
            commit: commit
        )
    }

    func reject(
        linkID: UUID,
        ticket: UUID,
        session: UUID,
        reply: NonAnswerReply,
        frameWaitTimeoutMs: UInt64
    ) async -> AuthorityReplyCommitOutcome {
        await inner.reject(
            linkID: linkID,
            ticket: ticket,
            session: session,
            reply: reply,
            frameWaitTimeoutMs: frameWaitTimeoutMs
        )
    }

    func cancelTicket(_ ticket: UUID) async -> (connectionID: UUID, connection: any SignalingConnection)? {
        await inner.cancelTicket(ticket)
    }

    func handleTicketDisconnect(ticket: UUID, reason: SignalFailure) async {
        await inner.handleTicketDisconnect(ticket: ticket, reason: reason)
    }

    func closeConnection(_ connectionID: UUID) async {
        await inner.closeConnection(connectionID)
    }
}

private final class StressControlledServerCodec: AdmissionAuthorityBackedCodec, @unchecked Sendable {
    let inner: CoreServerSignalingCodec
    let proxy: StressAuthorityProxy
    var admissionAuthority: any SignalingAdmissionAuthority { proxy }

    private struct GateState {
        var beforeFrame: (frameType: UInt8, gate: StressGate, onCompleted: StressSignal?)?
        var afterAcceptOffer: StressGate?
        var allGates: [StressGate] = []
        var allSignals: [StressSignal] = []
    }

    private let gates = OSAllocatedUnfairLock(initialState: GateState())

    init(inner: CoreServerSignalingCodec, proxy: StressAuthorityProxy) {
        self.inner = inner
        self.proxy = proxy
    }

    func armBeforeFrameGate(frameType: UInt8, gate: StressGate, onCompleted: StressSignal? = nil) {
        gates.withLock { s in
            s.beforeFrame = (frameType, gate, onCompleted)
            s.allGates.append(gate)
            if let onCompleted { s.allSignals.append(onCompleted) }
        }
    }

    func armAfterAcceptOfferGate(_ gate: StressGate) {
        gates.withLock { s in
            s.afterAcceptOffer = gate
            s.allGates.append(gate)
        }
    }

    func releaseAllGates() {
        let (list, sigs) = gates.withLock { s -> ([StressGate], [StressSignal]) in
            s.beforeFrame = nil
            s.afterAcceptOffer = nil
            let g = s.allGates
            let sg = s.allSignals
            s.allGates.removeAll()
            s.allSignals.removeAll()
            return (g, sg)
        }
        for g in list { g.release() }
        for sg in sigs { sg.signal() }
    }

    fileprivate func takeBeforeGate(forFrameType frameType: UInt8) -> (gate: StressGate, onCompleted: StressSignal?)? {
        gates.withLock { s in
            if let entry = s.beforeFrame, entry.frameType == frameType {
                s.beforeFrame = nil
                return (entry.gate, entry.onCompleted)
            }
            return nil
        }
    }

    fileprivate func takeAfterAcceptOfferGate() -> StressGate? {
        gates.withLock { s in
            let g = s.afterAcceptOffer
            s.afterAcceptOffer = nil
            return g
        }
    }

    func makeExchange(
        connectionID: UUID,
        boundary: LinkBoundary,
        firstFrameType: UInt8,
        closeConnection: @escaping @Sendable () -> Void
    ) async -> (any ServerSignalingExchange)? {
        guard let ex = await inner.makeExchange(
            connectionID: connectionID,
            boundary: boundary,
            firstFrameType: firstFrameType,
            closeConnection: closeConnection
        ) else {
            return nil
        }
        return StressControlledExchange(inner: ex, parent: self)
    }
}

private final class StressControlledExchange: AuthorityOfferAcceptingExchange, @unchecked Sendable {
    let inner: any ServerSignalingExchange
    let parent: StressControlledServerCodec

    init(inner: any ServerSignalingExchange, parent: StressControlledServerCodec) {
        self.inner = inner
        self.parent = parent
    }

    func handleFrame(_ frame: WireFrame, waitToken: UInt64?) async -> ServerFrameAction {
        let hook = parent.takeBeforeGate(forFrameType: frame.rawType)
        if let hook {
            await hook.gate.enterAndPause()
        }
        let result = await inner.handleFrame(frame, waitToken: waitToken)
        hook?.onCompleted?.signal()
        return result
    }

    func acceptOfferOnAuthority(
        frame: WireFrame,
        waitToken: UInt64?,
        connection: any SignalingConnection,
        boundary: LinkBoundary,
        expectedTarget: SignalingBoundTarget,
        listenerGeneration: UInt64,
        watchState: OfferWatchStateBox,
        newID: @escaping @Sendable () -> UUID
    ) async -> AuthorityOfferAction {
        let beforeHook = parent.takeBeforeGate(forFrameType: frame.rawType)
        if let beforeHook {
            await beforeHook.gate.enterAndPause()
        }
        let result: AuthorityOfferAction
        if let authInner = inner as? (any AuthorityOfferAcceptingExchange) {
            result = await authInner.acceptOfferOnAuthority(
                frame: frame,
                waitToken: waitToken,
                connection: connection,
                boundary: boundary,
                expectedTarget: expectedTarget,
                listenerGeneration: listenerGeneration,
                watchState: watchState,
                newID: newID
            )
        } else {
            result = .close
        }
        beforeHook?.onCompleted?.signal()
        if let afterGate = parent.takeAfterAcceptOfferGate() {
            await afterGate.enterAndPause()
        }
        return result
    }

    func encodeReply(_ reply: Reply) async -> EncodedServerReply {
        await inner.encodeReply(reply)
    }

    func handleWaitTimeout(waitToken: UInt64, deadlineMs: UInt64) async {
        await inner.handleWaitTimeout(waitToken: waitToken, deadlineMs: deadlineMs)
    }

    func abort(waitToken: UInt64?, reason: SignalFailure) async {
        await inner.abort(waitToken: waitToken, reason: reason)
    }
}

// MARK: - Stress Watchdog & Outstanding Wait Diagnostics

private final class StressSequenceDiagnostics: Sendable {
    private struct ActiveWait {
        let id: UInt64
        let label: String
        let startedAtNs: UInt64
        let detail: @Sendable () -> String
    }

    private struct State {
        var scenario: Int = -1
        var lastProgressNs: UInt64
        var steps: [String] = []
        var nextWaitID: UInt64 = 1
        var activeWaits: [UInt64: ActiveWait] = [:]
        var debugProviders: [(label: String, provider: @Sendable () -> String)] = []
    }

    let shard: Int
    let baseSeed: UInt64
    let sequenceIndex: Int
    let sequenceSeed: UInt64
    let startedAtNs: UInt64
    private let state: OSAllocatedUnfairLock<State>

    init(shard: Int, baseSeed: UInt64, sequenceIndex: Int, sequenceSeed: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        self.shard = shard
        self.baseSeed = baseSeed
        self.sequenceIndex = sequenceIndex
        self.sequenceSeed = sequenceSeed
        self.startedAtNs = now
        self.state = OSAllocatedUnfairLock(initialState: State(lastProgressNs: now))
    }

    var lastProgressNs: UInt64 {
        state.withLock { $0.lastProgressNs }
    }

    func lastProgressNsNonBlocking() -> UInt64? {
        state.withLockIfAvailable { $0.lastProgressNs }
    }

    func setScenario(_ scenario: Int) {
        let now = DispatchTime.now().uptimeNanoseconds
        state.withLock { s in
            s.scenario = scenario
            s.lastProgressNs = now
        }
    }

    func recordStep(_ step: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        let relMs = (now >= startedAtNs) ? ((now - startedAtNs) / 1_000_000) : 0
        state.withLock { s in
            s.lastProgressNs = now
            s.steps.append("+\(relMs)ms:\(step)")
        }
    }

    func addProvider(_ label: String, _ provider: @escaping @Sendable () -> String) {
        state.withLock { s in
            s.debugProviders.append((label, provider))
        }
    }

    func withWait<T>(
        _ label: String,
        detail: @escaping @Sendable () -> String = { "" },
        _ body: () async -> T
    ) async -> T {
        let now = DispatchTime.now().uptimeNanoseconds
        let waitID: UInt64 = state.withLock { s in
            let id = s.nextWaitID
            s.nextWaitID &+= 1
            s.lastProgressNs = now
            s.activeWaits[id] = ActiveWait(id: id, label: label, startedAtNs: now, detail: detail)
            return id
        }
        defer {
            let endNow = DispatchTime.now().uptimeNanoseconds
            state.withLock { s in
                _ = s.activeWaits.removeValue(forKey: waitID)
                s.lastProgressNs = endNow
            }
        }
        return await body()
    }

    func dump(nowNs: UInt64) -> String {
        guard let snap = state.withLockIfAvailable({ s in
            (
                s.scenario,
                s.lastProgressNs,
                s.steps,
                Array(s.activeWaits.values).sorted { $0.id < $1.id },
                s.debugProviders
            )
        }) else {
            let elapsedMs = (nowNs >= startedAtNs) ? ((nowNs - startedAtNs) / 1_000_000) : 0
            return "shard=\(shard) baseSeed=\(String(format: "0x%016llx", baseSeed)) sequence=\(sequenceIndex) seqSeed=\(String(format: "0x%016llx", sequenceSeed)) elapsedMs=\(elapsedMs) diagState=<LOCK_HELD>"
        }
        let (scenario, lastNs, steps, waits, providers) = snap
        let elapsedMs = (nowNs >= startedAtNs) ? ((nowNs - startedAtNs) / 1_000_000) : 0
        let stallMs = (nowNs >= lastNs) ? ((nowNs - lastNs) / 1_000_000) : 0
        var lines: [String] = []
        lines.append(
            "shard=\(shard) baseSeed=\(String(format: "0x%016llx", baseSeed)) "
                + "sequence=\(sequenceIndex) seqSeed=\(String(format: "0x%016llx", sequenceSeed)) "
                + "scenario=\(scenario) elapsedMs=\(elapsedMs) stallMs=\(stallMs)"
        )
        lines.append("  steps=[\(steps.joined(separator: " -> "))]")
        if waits.isEmpty {
            lines.append("  outstandingWaits=[<none registered>]")
        } else {
            lines.append("  outstandingWaits (\(waits.count)):")
            for w in waits {
                let wMs = (nowNs >= w.startedAtNs) ? ((nowNs - w.startedAtNs) / 1_000_000) : 0
                let extra = w.detail()
                if extra.isEmpty {
                    lines.append("    - wait#\(w.id) \(w.label) waitingMs=\(wMs)")
                } else {
                    lines.append("    - wait#\(w.id) \(w.label) waitingMs=\(wMs) state={\(extra)}")
                }
            }
        }
        if !providers.isEmpty {
            lines.append("  waitPrimitives (\(providers.count)):")
            for p in providers {
                lines.append("    * \(p.label): \(p.provider())")
            }
        }
        return lines.joined(separator: "\n")
    }
}

private final class StressWatchdogCoordinator: Sendable {
    enum Outcome: Sendable {
        case completed
        case failed(String)
        case watchdogTimeout(String)
    }

    private struct ShardMonitor {
        var initialStartNs: UInt64
        var lastObservedProgressNs: UInt64
        var diagnostics: StressSequenceDiagnostics?
    }

    private struct State {
        var monitoredShards: [Int: ShardMonitor] = [:]
        var finishedShards: Set<Int> = []
        var shardTasks: [Int: Task<Void, Never>] = [:]
        var resolved = false
        var shouldStop = false
        var outcome: Outcome?
        var continuation: CheckedContinuation<Outcome, Never>?
        var timer: DispatchSourceTimer?
    }

    private let baseSeed: UInt64
    private let shardCount: Int
    private let watchdogTimeoutNs: UInt64
    private let queue = DispatchQueue(label: "MicLinkSignaling.StressWatchdog", qos: .userInteractive)
    private let cancelQueue = DispatchQueue(label: "MicLinkSignaling.StressWatchdog.Cancel", qos: .utility)
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(baseSeed: UInt64, shardCount: Int, watchdogTimeoutNs: UInt64) {
        self.baseSeed = baseSeed
        self.shardCount = shardCount
        self.watchdogTimeoutNs = watchdogTimeoutNs
    }

    var shouldStop: Bool {
        state.withLock { $0.shouldStop }
    }

    func registerShardTask(shard: Int, task: Task<Void, Never>) {
        let cancelNow = state.withLock { s -> Bool in
            if s.shouldStop { return true }
            s.shardTasks[shard] = task
            return false
        }
        if cancelNow {
            cancelQueue.async { task.cancel() }
        }
    }

    func beginSequence(shard: Int, diagnostics: StressSequenceDiagnostics) {
        state.withLock { s in
            guard !s.finishedShards.contains(shard) else { return }
            if var monitor = s.monitoredShards[shard] {
                monitor.diagnostics = diagnostics
                monitor.lastObservedProgressNs = max(monitor.lastObservedProgressNs, diagnostics.startedAtNs)
                s.monitoredShards[shard] = monitor
            } else {
                s.monitoredShards[shard] = ShardMonitor(
                    initialStartNs: diagnostics.startedAtNs,
                    lastObservedProgressNs: diagnostics.startedAtNs,
                    diagnostics: diagnostics
                )
            }
        }
    }

    func markShardFinished(_ shard: Int) {
        let toFinish: (CheckedContinuation<Outcome, Never>?, DispatchSourceTimer?, Outcome)? = state.withLock { s in
            s.monitoredShards.removeValue(forKey: shard)
            s.finishedShards.insert(shard)
            guard !s.resolved, s.finishedShards.count >= shardCount else { return nil }
            s.resolved = true
            s.shouldStop = true
            let out = s.outcome ?? .completed
            s.outcome = out
            let cont = s.continuation
            s.continuation = nil
            let t = s.timer
            s.timer = nil
            return (cont, t, out)
        }
        if let (cont, timer, out) = toFinish {
            timer?.cancel()
            cont?.resume(returning: out)
        }
    }

    func signalFailure(_ report: String) {
        let toFinish: (CheckedContinuation<Outcome, Never>?, DispatchSourceTimer?, [Task<Void, Never>])? = state.withLock { s in
            s.shouldStop = true
            guard !s.resolved else { return nil }
            s.resolved = true
            s.outcome = .failed(report)
            let cont = s.continuation
            s.continuation = nil
            let t = s.timer
            s.timer = nil
            let tasks = Array(s.shardTasks.values)
            return (cont, t, tasks)
        }
        if let (cont, timer, tasks) = toFinish {
            timer?.cancel()
            // Resume XCTest FIRST, then cancel worker tasks separately so a blocked
            // cancellation handler cannot stall failure delivery.
            cont?.resume(returning: .failed(report))
            if !tasks.isEmpty {
                cancelQueue.async {
                    for task in tasks { task.cancel() }
                }
            }
        }
    }

    func run(_ launchShards: @Sendable (StressWatchdogCoordinator) -> Void) async -> Outcome {
        await withCheckedContinuation { continuation in
            let launchNowNs = DispatchTime.now().uptimeNanoseconds
            let immediate: Outcome? = state.withLock { s in
                if let existing = s.outcome {
                    return existing
                }
                // Register every shard's initial deadline BEFORE launching any shard task so
                // a shard that never reaches `beginSequence` is still monitored and timed out.
                for shard in 0..<shardCount where !s.finishedShards.contains(shard) {
                    if s.monitoredShards[shard] == nil {
                        s.monitoredShards[shard] = ShardMonitor(
                            initialStartNs: launchNowNs,
                            lastObservedProgressNs: launchNowNs,
                            diagnostics: nil
                        )
                    }
                }
                s.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return
            }

            let pollMs = max(20, min(200, Int(watchdogTimeoutNs / 4_000_000)))
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(pollMs), repeating: .milliseconds(pollMs))
            timer.setEventHandler { [weak self] in
                self?.checkWatchdog()
            }
            let startTimer = state.withLock { s -> Bool in
                guard !s.resolved else { return false }
                s.timer = timer
                return true
            }
            if startTimer {
                timer.resume()
            } else {
                timer.cancel()
                timer.resume()
            }

            launchShards(self)
        }
    }

    private func checkWatchdog() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        struct ShardCheckEntry {
            let shard: Int
            let initialStartNs: UInt64
            let diagnostics: StressSequenceDiagnostics?
            let lastProgressNs: UInt64
            let isStalled: Bool
        }

        let entries: [ShardCheckEntry] = state.withLock { s in
            guard !s.resolved else { return [] }
            return s.monitoredShards.keys.sorted().compactMap { shard -> ShardCheckEntry? in
                guard var monitor = s.monitoredShards[shard] else { return nil }
                if let liveProgressNs = monitor.diagnostics?.lastProgressNsNonBlocking() {
                    monitor.lastObservedProgressNs = max(monitor.lastObservedProgressNs, liveProgressNs)
                    s.monitoredShards[shard] = monitor
                }
                let lastNs = monitor.lastObservedProgressNs
                let stalled = nowNs >= lastNs && (nowNs - lastNs) >= watchdogTimeoutNs
                return ShardCheckEntry(
                    shard: shard,
                    initialStartNs: monitor.initialStartNs,
                    diagnostics: monitor.diagnostics,
                    lastProgressNs: lastNs,
                    isStalled: stalled
                )
            }
        }
        let stalledEntries = entries.filter(\.isStalled)
        guard !stalledEntries.isEmpty else { return }

        // Build timeout report using independently maintained progress data + strictly non-blocking
        // snapshot providers (every provider uses trylock / `withLockIfAvailable`).
        var reportLines: [String] = []
        reportLines.append(
            "=== WATCHDOG STALL DETECTED (baseSeed=\(String(format: "0x%016llx", baseSeed)), stalledShards=\(stalledEntries.count)/\(entries.count)) ==="
        )
        for entry in stalledEntries {
            if let diag = entry.diagnostics {
                reportLines.append("[STALLED]\n\(diag.dump(nowNs: nowNs))")
            } else {
                let stallMs = (nowNs >= entry.initialStartNs) ? ((nowNs - entry.initialStartNs) / 1_000_000) : 0
                reportLines.append(
                    "[STALLED NOT_STARTED]\nshard=\(entry.shard) baseSeed=\(String(format: "0x%016llx", baseSeed)) never reached beginSequence; stallMs=\(stallMs)"
                )
            }
        }
        let stalledShards = Set(stalledEntries.map(\.shard))
        for entry in entries where !stalledShards.contains(entry.shard) {
            if let diag = entry.diagnostics {
                reportLines.append("[OTHER ACTIVE SHARD]\n\(diag.dump(nowNs: nowNs))")
            } else {
                let elapsedMs = (nowNs >= entry.initialStartNs) ? ((nowNs - entry.initialStartNs) / 1_000_000) : 0
                reportLines.append(
                    "[OTHER SHARD NOT_STARTED]\nshard=\(entry.shard) elapsedMs=\(elapsedMs)"
                )
            }
        }
        let report = reportLines.joined(separator: "\n")

        let toFinish: (CheckedContinuation<Outcome, Never>?, DispatchSourceTimer?, [Task<Void, Never>])? = state.withLock { s in
            guard !s.resolved else { return nil }
            s.resolved = true
            s.shouldStop = true
            s.outcome = .watchdogTimeout(report)
            let cont = s.continuation
            s.continuation = nil
            let t = s.timer
            s.timer = nil
            let tasks = Array(s.shardTasks.values)
            return (cont, t, tasks)
        }
        if let (cont, timer, tasks) = toFinish {
            timer?.cancel()
            // Resolve XCTest FIRST before cancelling workers asynchronously so a blocked
            // cancellation handler on any worker task can NEVER hang the watchdog!
            cont?.resume(returning: .watchdogTimeout(report))
            if !tasks.isEmpty {
                cancelQueue.async {
                    for task in tasks { task.cancel() }
                }
            }
        }
    }
}
