// SPDX-License-Identifier: MIT

import CMicLinkRT
import Darwin
import Foundation
import MicLinkCore
import os
import XCTest

@testable import MicLinkRTC

/// Tests for `ProcessRunClock`, `RouteWorkerThread`, `SyncReply`, `RouteWatchdog`, and:
/// - Pure watchdog without worker replacement or quarantine:
///   caller timeout -> probe in 50 ms process-run steps -> `.degraded` -> `.restartRecommended` (> 10 s)
///   -> automatic recovery back to `.healthy` and `restartText == nil` when the same worker moves again.
/// - atomic pending/completed/cancelled `SyncReply` ensures cancelled openings never commit
///   and never leak consumer slots, while closes always take effect.
/// - detached native teardown runs on `detachedTeardownQueue` and never blocks `failQueue`.
/// - RT scheduling refusal falls back to high priority and increments counter.
final class RouteWorkerSupervisorTests: XCTestCase {

    private final class FakeWorkerTarget: RouteWatchdogTarget, @unchecked Sendable {
        let ring = cmic_playout_ring_create(48_000, 2)
        let mailbox = RouteMailbox<Action>()
        let shutdownFlag = CMicAtomicBool(false)
        let progress = CMicAtomicUInt64(0)
        let probeAnswered = CMicAtomicInt32(0)
        let watchdog: RouteWatchdog
        let stallGate = OSAllocatedUnfairLock<DispatchSemaphore?>(initialState: nil)
        let stallEntered = DispatchSemaphore(value: 0)
        var worker: RouteWorkerThread!

        enum Action: Sendable {
            case ping(SyncReply<Bool>)
            case cancellableOpen(SyncReply<Bool>, CMicAtomicBool)
            case unconditionalClose(SyncReply<Bool>, CMicAtomicBool)
            case stall(SyncReply<Bool>)
            case probe(SyncReply<Bool>)
            case stop
        }

        init(policy: RouteTimingPolicy) {
            self.watchdog = RouteWatchdog(timingPolicy: policy)
            let wd = self.watchdog
            self.worker = RouteWorkerThread.spawn(
                name: "TestWatchdogWorker",
                simulateRefusal: policy.simulateRTSchedulingRefusal,
                onPolicyResult: { granted, _ in wd.recordPolicyResult(granted) }
            ) { [weak self] in self?.runLoop() }
        }

        deinit {
            shutdown()
            cmic_playout_ring_destroy(ring)
        }

        var workerProgressCount: UInt64 { progress.load() }

        func enqueue(_ action: Action) {
            mailbox.enqueue(action)
            cmic_playout_ring_notify_mailbox(ring)
        }

        func enqueueProbe(_ reply: SyncReply<Bool>) { enqueue(.probe(reply)) }

        func shutdown() {
            watchdog.markShutDown()
            shutdownFlag.store(true)
            enqueue(.stop)
            _ = worker.joinBounded(timeoutNs: 500_000_000)
        }

        func releaseStall() {
            let sem = stallGate.withLock { s -> DispatchSemaphore? in let c = s; s = nil; return c }
            sem?.signal()
        }

        private func runLoop() {
            var scratch: [Action] = []
            while !shutdownFlag.load() {
                _ = cmic_playout_ring_clear_mailbox_pending(ring)
                mailbox.drain(into: &scratch)
                for item in scratch {
                    switch item {
                    case .ping(let r):
                        _ = r.commitIfPending(true)
                    case let .cancellableOpen(r, flag):
                        if !r.isCancelled { _ = r.commitIfPending(true) { flag.store(true) } }
                    case let .unconditionalClose(r, flag):
                        flag.store(false)
                        _ = r.commitIfPending(true)
                    case .probe(let r):
                        _ = probeAnswered.addAndFetch(1)
                        _ = r.commitIfPending(true)
                    case .stall(let r):
                        let sem = DispatchSemaphore(value: 0)
                        stallGate.withLock { $0 = sem }
                        stallEntered.signal()
                        sem.wait()
                        _ = r.commitIfPending(true)
                    case .stop:
                        return
                    }
                    _ = progress.addAndFetch(1)
                    if watchdog.isStalledAtomic.load() { watchdog.markRecoveredFromWorker() }
                }
                if shutdownFlag.load() { return }
                cmic_playout_ring_wait(ring, false, 256, 5_000_000)
            }
        }
    }

    func testProductionWatchdogThresholdsAre1sDegradedAnd10sRestartText() {
        let p = RouteTimingPolicy.production
        XCTAssertEqual(p.callerWaitTimeoutNs, 1_000_000_000)
        XCTAssertEqual(p.probeStepMs, 50)
        XCTAssertEqual(p.degradedProbeSteps, 20, "20 * 50 ms = 1.0 s process-run time -> .degraded")
        XCTAssertEqual(p.restartTextSteps, 200, "200 * 50 ms = 10.0 s process-run time -> .restartRecommended")
        XCTAssertNil(RouteHealthState.healthy.restartText)
        XCTAssertNil(RouteHealthState.degraded.restartText)
        XCTAssertNotNil(RouteHealthState.restartRecommended.restartText)
        XCTAssertTrue(RouteHealthState.restartRecommended.restartText!.lowercased().contains("restart"))
    }

    func testCallerTimeoutWithHealthyProbeSurvivalStaysHealthy() {
        // Generous 1.8 s probe window (60 * 30 ms) so releasing immediately after caller timeout
        // always lands cleanly inside the probe window without racing a fixed usleep.
        let policy = RouteTimingPolicy(callerWaitTimeoutNs: 80_000_000, probeStepMs: 30, degradedProbeSteps: 60, restartTextSteps: 120, simulateRTSchedulingRefusal: false)
        let target = FakeWorkerTarget(policy: policy)
        defer { target.shutdown() }

        let res: Bool? = target.watchdog.callSync(target: target) { target.enqueue(.stall($0)) }
        XCTAssertNil(res, "Caller must fail closed after callerWaitTimeoutNs")
        XCTAssertEqual(target.watchdog.callerTimeoutCount, 1)

        // Ensure worker actually entered stall before releasing it, then verify probe survives.
        XCTAssertEqual(target.stallEntered.wait(timeout: .now() + .seconds(15)), .success)
        target.releaseStall()

        XCTAssertTrue(waitForCondition { target.watchdog.probeSurvivedCount == 1 })
        XCTAssertEqual(target.watchdog.confirmedStallCount, 0)
        XCTAssertEqual(target.watchdog.healthState, .healthy)
        XCTAssertNil(target.watchdog.restartNoticeText)

        let ping: Bool? = target.watchdog.callSync(target: target) { target.enqueue(.ping($0)) }
        XCTAssertEqual(ping, true)
    }

    func testPureWatchdogDegradedThenRestartTextThenAutomaticRecoveryOnSameWorker() {
        let policy = RouteTimingPolicy(callerWaitTimeoutNs: 40_000_000, probeStepMs: 20, degradedProbeSteps: 4, restartTextSteps: 12, simulateRTSchedulingRefusal: true)
        let target = FakeWorkerTarget(policy: policy)
        defer { target.shutdown() }

        let observed = OSAllocatedUnfairLock<[RouteHealthState]>(initialState: [])
        let degradedChecked = OSAllocatedUnfairLock<Bool>(initialState: false)
        target.watchdog.onHealthStateChanged = { [weak target] st in
            observed.withLock { $0.append(st) }
            if st == .degraded {
                XCTAssertNil(st.restartText, "Degraded state must not yet show restart text")
                if let target {
                    _ = target.watchdog.confirmedStallCount
                }
                degradedChecked.withLock { $0 = true }
            }
        }

        // Block the single worker -> caller times out -> degraded -> >10s (scaled 12 steps) restart text!
        let res: Bool? = target.watchdog.callSync(target: target) { target.enqueue(.stall($0)) }
        XCTAssertNil(res)

        XCTAssertTrue(waitForCondition { degradedChecked.withLock { $0 } && target.watchdog.healthState == .restartRecommended })
        XCTAssertNotNil(target.watchdog.restartNoticeText, "Stall past threshold must show restart text")
        XCTAssertTrue(target.watchdog.requiresAppRestart)
        XCTAssertEqual(target.watchdog.confirmedStallCount, 1)

        // Release the SAME worker -> health automatically returns to .healthy and restart text disappears!
        target.releaseStall()
        XCTAssertTrue(waitForCondition { target.watchdog.healthState == .healthy })
        XCTAssertNil(target.watchdog.restartNoticeText, "Restart text must disappear automatically on recovery")
        XCTAssertFalse(target.watchdog.requiresAppRestart)
        XCTAssertEqual(target.watchdog.recoveryCount, 1)

        // Same worker immediately answers requests again (use generous timeout so a scheduling pause cannot flake ping).
        target.watchdog.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 2_000_000_000 }
        let ping: Bool? = target.watchdog.callSync(target: target) { target.enqueue(.ping($0)) }
        XCTAssertEqual(ping, true)

        XCTAssertTrue(waitForCondition { observed.withLock { $0 == [.degraded, .restartRecommended, .healthy] } })
        XCTAssertEqual(target.watchdog.rtSchedulingRefusalCount, 1, "Simulated RT scheduling refusal must be counted")
    }

    /// rule test: Atomic pending/completed/cancelled reply guarantees a cancelled opening
    /// NEVER commits (including adapter allocations, gate opens, and routes), while closes ALWAYS commit.
    func testCancelledOpeningNeverCommitsAndCloseAlwaysCommits() {
        // 1. Unit-level SyncReply mutual exclusion
        let r1 = SyncReply<Int>()
        XCTAssertNil(r1.waitOrCancel(timeoutNs: 1_000_000))
        XCTAssertTrue(r1.isCancelled)
        var mutated = false
        XCTAssertFalse(r1.commitIfPending(42) { mutated = true }, "Cancelled SyncReply must reject late commit")
        XCTAssertFalse(mutated, "applyBeforePublish must NEVER execute on a cancelled SyncReply")

        // 2. Real CaptureFanOut + PlayoutRouter: timed-out allocation/open/route never leak or activate;
        //    timed-out close/retire always takes effect once worker resumes.
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true)
        let router = PlayoutRouter()
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmtOut, buffer: 0.01, latency: 0), onDevice: true))

        guard let cap1 = fanOut.makeAdapter(), let play1 = router.makeAdapter() else { return XCTFail() }
        let admC = FakeADMDelegate(); admC.device = cap1
        let admP = FakeADMDelegate(); admP.device = play1; admP.setPlayoutFillValue(1234)
        XCTAssertTrue(cap1.initialize(with: admC)); XCTAssertTrue(cap1.initializeRecording()); XCTAssertTrue(cap1.startRecording())
        XCTAssertTrue(waitForCondition { cap1.isADMReady })
        XCTAssertTrue(cap1.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))
        XCTAssertTrue(play1.initialize(with: admP)); XCTAssertTrue(play1.initializePlayout()); XCTAssertTrue(play1.startPlayout())

        // Narrow callerWaitTimeoutNs only around the deliberate stall so slow setup/recovery cannot flake.
        fanOut.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 40_000_000; $0.probeStepMs = 20; $0.degradedProbeSteps = 10; $0.restartTextSteps = 30 }

        // Stall capture worker mid-deliver -> attempt makeAdapter() (opening, must cancel & NOT leak slot!)
        // and setExternalGateSync(false) (close, must ALWAYS commit!).
        let capStallIn = DispatchSemaphore(value: 0), capStallOut = DispatchSemaphore(value: 0)
        let capOnce = RTAtomicInt32(0)
        fanOut.testingHookBeforeDeliver = {
            if capOnce.compareExchange(expected: 0, desired: 1) {
                capStallIn.signal(); _ = capStallOut.wait(timeout: .now() + .seconds(15))
            }
        }
        let samples = [Int16](repeating: 55, count: 480)
        samples.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmtIn, hostTime: mach_absolute_time()) }
        XCTAssertEqual(capStallIn.wait(timeout: .now() + .seconds(15)), .success)

        // Timed-out allocation must return nil and MUST NOT consume slot #2 when worker resumes!
        XCTAssertNil(fanOut.makeAdapter(), "Timed-out capture makeAdapter must fail")
        // Timed-out gate close must still take effect when worker resumes!
        XCTAssertFalse(cap1.setExternalGateSync(false, nowNs: cmic_monotonic_now_ns()))

        fanOut.testingHookBeforeDeliver = nil
        capStallOut.signal()
        fanOut.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 2_000_000_000 }
        XCTAssertTrue(waitForCondition { !cap1.isGateOpen }, "Timed-out gate close must still take effect after worker resumes")
        XCTAssertEqual(fanOut.attachedConsumerCount, 1, "Cancelled makeAdapter must NOT leak a capture slot")
        let cap2 = fanOut.makeAdapter()
        XCTAssertNotNil(cap2, "Slot #2 must remain available after cancelled makeAdapter")

        // Also test cancelled playout makeAdapter + cancelled route(to: play1)!
        router.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 40_000_000; $0.probeStepMs = 20; $0.degradedProbeSteps = 10; $0.restartTextSteps = 30 }
        let playStallIn = DispatchSemaphore(value: 0), playStallOut = DispatchSemaphore(value: 0)
        let playOnce = RTAtomicInt32(0)
        router.testingHookBeforePull = {
            if playOnce.compareExchange(expected: 0, desired: 1) {
                playStallIn.signal(); _ = playStallOut.wait(timeout: .now() + .seconds(15))
            }
        }
        XCTAssertEqual(playStallIn.wait(timeout: .now() + .seconds(15)), .success)

        XCTAssertNil(router.makeAdapter(), "Timed-out playout makeAdapter must fail")
        XCTAssertEqual(router.route(to: play1), .failed, "Timed-out route(to:) must fail")

        router.testingHookBeforePull = nil
        playStallOut.signal()
        router.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 2_000_000_000 }
        XCTAssertTrue(waitForCondition { router.healthState == .healthy })
        // Process one ping via makeAdapter() to confirm worker drained cancelled items without applying them.
        let play2 = router.makeAdapter()
        XCTAssertNotNil(play2, "Cancelled playout makeAdapter must NOT leak slot #2")
        XCTAssertNil(router.routedAdapter, "Cancelled route(to: play1) must NEVER activate late after timeout!")

        cap1.detach(); cap2?.detach(); play1.detach(); play2?.detach()
    }

    /// rule test: a blocked detached native teardown on `detachedTeardownQueue`
    /// never blocks `failQueue` from delivering `.unavailable` or health-state notifications.
    func testBlockedDetachedTeardownNeverBlocksFailQueueNotifications() {
        let blockEntered = DispatchSemaphore(value: 0)
        let blockRelease = DispatchSemaphore(value: 0)
        RouteUtilityQueues.detachedTeardownQueue.async {
            blockEntered.signal()
            _ = blockRelease.wait(timeout: .now() + .seconds(15))
        }
        XCTAssertEqual(blockEntered.wait(timeout: .now() + .seconds(15)), .success)
        defer { blockRelease.signal() }

        let notifDelivered = DispatchSemaphore(value: 0)
        let t0 = cmic_monotonic_now_ns()
        RouteUtilityQueues.failQueue.async { notifDelivered.signal() }
        // Non-blocking isolation is proven structurally because `blockRelease` is only signaled in `defer`;
        // widen wall-clock sanity bound under SKYMIC_SLOW_MACHINE=1 for scheduling pauses.
        XCTAssertEqual(notifDelivered.wait(timeout: .now() + .seconds(15)), .success, "failQueue must never block behind detachedTeardownQueue")
        let ms = Double(cmic_monotonic_now_ns() - t0) / 1_000_000.0
        XCTAssertLessThan(ms, isSlowMachine ? 5_000.0 : 200.0)
    }

    func testProcessRunClockCountsOnlyWhenAcquired() {
        let clock = ProcessRunClock(stepDurationMs: 20)
        let t0 = clock.currentTick
        usleep(60_000)
        XCTAssertEqual(clock.currentTick, t0, "Idle ProcessRunClock must not wake or tick")

        clock.acquire()
        // A busy machine may deliver 20 ms steps late, so wait for the ticks instead of a fixed time.
        XCTAssertTrue(waitForCondition { clock.currentTick >= t0 + 3 })
        let t1 = clock.currentTick
        clock.release()
        XCTAssertGreaterThanOrEqual(t1 - t0, 3)

        // Wait deterministically until the clock thread parks in pthread_cond_wait before snapshotting t2,
        // so an in-flight nanosleep delayed >60 ms on a busy runner cannot increment t2 during the check.
        XCTAssertTrue(waitForCondition { clock.isIdleWaitingForTesting }, "Released ProcessRunClock thread must return to idle cond-wait")
        let t2 = clock.currentTick
        usleep(80_000)
        XCTAssertEqual(clock.currentTick, t2, "Released ProcessRunClock must return to 0 wakeups")
    }

    // MARK: - M1: Verification required from birth & failed configureLinkAuthorization aborts link creation

    func testM1ConsumerRequiresVerificationFromBirthAndFailedConfigureFailsLinkCreation() {
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1), fmtOut = PCMFormat(sampleRate: 48_000, channels: 2)
        let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.20.1", index: 11)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true)
        let router = PlayoutRouter()
        router.handleOutputStreamEvent(.willStart(StreamTiming(fmtOut, buffer: 0.01, latency: 0), onDevice: true))

        // 1. Sender: consumer allocated for a link MUST have requiresVerification=true from birth,
        //    and stalling worker between allocation and configureLinkAuthorization MUST fail link creation with .unavailable!
        guard let stallHelperCap = fanOut.makeAdapter() else { return XCTFail() }
        let admCap = FakeADMDelegate(); admCap.device = stallHelperCap
        XCTAssertTrue(stallHelperCap.initialize(with: admCap)); XCTAssertTrue(stallHelperCap.initializeRecording()); XCTAssertTrue(stallHelperCap.startRecording())
        XCTAssertTrue(waitForCondition { stallHelperCap.isADMReady })
        XCTAssertTrue(stallHelperCap.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))

        let capStallIn = DispatchSemaphore(value: 0), capStallOut = DispatchSemaphore(value: 0), capOnce = RTAtomicInt32(0)
        var txCfg = RTCLinkConfiguration(requireExplicitGate: false, statsPollIntervalMs: 0)
        txCfg.testingHookBeforeConfigureAuth = { auth in
            // Check birth state BEFORE configureLinkAuthorization runs: link consumer must already require verification!
            XCTAssertFalse(auth.isBoundaryVerified, "M1: sender link consumer must require verification from birth")
            XCTAssertFalse(auth.isAudioAuthorized, "M1: sender link consumer must not be authorized at birth")
            XCTAssertEqual(fanOut.attachedConsumerCount, 2)
            fanOut.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 50_000_000; $0.probeStepMs = 20; $0.degradedProbeSteps = 10; $0.restartTextSteps = 30 }
            fanOut.testingHookBeforeDeliver = {
                if capOnce.compareExchange(expected: 0, desired: 1) {
                    capStallIn.signal(); _ = capStallOut.wait(timeout: .now() + .seconds(15))
                }
            }
            let buf = [Int16](repeating: 11, count: 480)
            buf.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmtIn, hostTime: mach_absolute_time()) }
            XCTAssertEqual(capStallIn.wait(timeout: .now() + .seconds(15)), .success)
        }
        XCTAssertThrowsError(try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: boundary, fanOut: fanOut, configuration: txCfg)) { err in
            XCTAssertEqual(err as? SignalFailure, .unavailable, "M1: failed configureLinkAuthorization must throw .unavailable")
        }
        fanOut.testingHookBeforeDeliver = nil; capStallOut.signal()
        fanOut.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 2_000_000_000 }
        XCTAssertTrue(waitForCondition { fanOut.attachedConsumerCount == 1 }, "M1: failed sender link must retire its consumer")

        // Verify birth-verification directly: even BEFORE configureLinkAuthorization, a link-allocated consumer is unverified!
        guard let birthCap = fanOut.makeAdapter(requiresVerification: true, externalGate: true) else { return XCTFail() }
        XCTAssertFalse(birthCap.isBoundaryVerified, "M1: consumer allocated for a link must require verification from birth")
        XCTAssertFalse(birthCap.isAudioAuthorized)
        birthCap.detach()
        stallHelperCap.detach()

        // 2. Receiver: same proof on PlayoutRouter!
        guard let stallHelperPlay = router.makeAdapter() else { return XCTFail() }
        let admPlay = FakeADMDelegate(); admPlay.device = stallHelperPlay; admPlay.setPlayoutFillValue(123)
        XCTAssertTrue(stallHelperPlay.initialize(with: admPlay)); XCTAssertTrue(stallHelperPlay.initializePlayout()); XCTAssertTrue(stallHelperPlay.startPlayout())

        let playStallIn = DispatchSemaphore(value: 0), playStallOut = DispatchSemaphore(value: 0), playOnce = RTAtomicInt32(0)
        var rxCfg = RTCLinkConfiguration(requireExplicitGate: false, statsPollIntervalMs: 0)
        rxCfg.testingHookBeforeConfigureAuth = { auth in
            XCTAssertFalse(auth.isBoundaryVerified, "M1: receiver link consumer must require verification from birth")
            XCTAssertFalse(auth.isAudioAuthorized, "M1: receiver link consumer must not be authorized at birth")
            router.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 50_000_000; $0.probeStepMs = 20; $0.degradedProbeSteps = 10; $0.restartTextSteps = 30 }
            router.testingHookBeforePull = {
                if playOnce.compareExchange(expected: 0, desired: 1) {
                    playStallIn.signal(); _ = playStallOut.wait(timeout: .now() + .seconds(15))
                }
            }
            XCTAssertEqual(playStallIn.wait(timeout: .now() + .seconds(15)), .success)
        }
        XCTAssertThrowsError(try RTCLink.makeReceiverWithoutPeerConnectionForTesting(boundary: boundary, playoutRouter: router, configuration: rxCfg)) { err in
            XCTAssertEqual(err as? SignalFailure, .unavailable, "M1: failed receiver configureLinkAuthorization must throw .unavailable")
        }
        router.testingHookBeforePull = nil; playStallOut.signal()
        router.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 2_000_000_000 }
        XCTAssertTrue(waitForCondition { router.healthState == .healthy })
        // Slot #2 must be freed after consumer retirement!
        guard let birthPlay = router.makeAdapter(requiresVerification: true, externalGate: true) else {
            return XCTFail("M1: receiver slot #2 must be freed after failed link creation")
        }
        XCTAssertFalse(birthPlay.isBoundaryVerified, "M1: playout consumer allocated for a link must require verification from birth")
        XCTAssertFalse(birthPlay.isAudioAuthorized)
        birthPlay.detach()
        stallHelperPlay.detach()
    }

    // MARK: - M2: Timed-out setGate(true) fails link with .unavailable like timed-out close

    func testM2TimedOutSetGateTrueFailsLinkWithUnavailableAndNeverOpensLate() throws {
        let fmtIn = PCMFormat(sampleRate: 48_000, channels: 1)
        let boundary = LinkBoundary(local: "100.64.10.1", remote: "100.64.20.1", index: 11)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmtIn, buffer: 0.01, latency: 0), initiallyActive: true)

        guard let helper = fanOut.makeAdapter() else { return XCTFail() }
        let admH = FakeADMDelegate(); admH.device = helper
        XCTAssertTrue(helper.initialize(with: admH)); XCTAssertTrue(helper.initializeRecording()); XCTAssertTrue(helper.startRecording())
        XCTAssertTrue(waitForCondition { helper.isADMReady })
        XCTAssertTrue(helper.setExternalGateSync(true, nowNs: cmic_monotonic_now_ns()))

        let cfg = RTCLinkConfiguration(requireExplicitGate: true, statsPollIntervalMs: 0)
        let link = try RTCLink.makeSenderWithoutPeerConnectionForTesting(boundary: boundary, fanOut: fanOut, configuration: cfg)
        let closedReason = OSAllocatedUnfairLock<SignalFailure?>(initialState: nil)
        link.onEvent = { ev in if case .closed(let r) = ev { closedReason.withLock { $0 = r } } }

        // Stall worker via helper delivery, then narrow timeout right before setGate(true)!
        let stallIn = DispatchSemaphore(value: 0), stallOut = DispatchSemaphore(value: 0), once = RTAtomicInt32(0)
        fanOut.testingHookBeforeDeliver = {
            if once.compareExchange(expected: 0, desired: 1) {
                stallIn.signal(); _ = stallOut.wait(timeout: .now() + .seconds(15))
            }
        }
        let buf = [Int16](repeating: 44, count: 480)
        buf.withUnsafeBufferPointer { fanOut.deliver(samples: $0.baseAddress!, frames: 480, format: fmtIn, hostTime: mach_absolute_time()) }
        XCTAssertEqual(stallIn.wait(timeout: .now() + .seconds(15)), .success)

        fanOut.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 50_000_000; $0.probeStepMs = 20; $0.degradedProbeSteps = 10; $0.restartTextSteps = 30 }
        link.setGate(true)
        XCTAssertTrue(link.isClosed, "M2: timed-out setGate(true) must close link immediately")
        XCTAssertEqual(closedReason.withLock { $0 }, .unavailable, "M2: timed-out setGate(true) must emit .closed(.unavailable)")
        XCTAssertFalse(link.isAudioGateOpen)

        fanOut.testingHookBeforeDeliver = nil; stallOut.signal()
        fanOut.updateTimingPolicyForTesting { $0.callerWaitTimeoutNs = 2_000_000_000 }
        XCTAssertTrue(waitForCondition { fanOut.attachedConsumerCount == 1 })
        XCTAssertFalse(link.isAudioGateOpen, "M2: cancelled setGate(true) must never open after worker resumes")
        helper.detach()
    }

    // MARK: - C2: Retained object passed after ADM timeout release is freed on utility queue

    func testC2RetainedObjectAfterADMTimeoutIsReleasedImmediately() {
        final class TrackedFactory: @unchecked Sendable {}
        let fmt = PCMFormat(sampleRate: 48_000, channels: 1)
        let fanOut = CaptureFanOut(initialTiming: StreamTiming(fmt, buffer: 0.01, latency: 0), initiallyActive: true, admWaitTicks: 2, admProbeTicks: 2)
        guard let cap = fanOut.makeAdapter() else { return XCTFail() }
        let unavail = DispatchSemaphore(value: 0)
        XCTAssertTrue(cap.configureLinkAuthorization(requiresVerification: false, externalGate: true, cacheLifetimeNs: 60_000_000) { unavail.signal() })
        let adm = FakeADMDelegate(); adm.device = cap
        XCTAssertTrue(cap.initialize(with: adm)); XCTAssertTrue(cap.initializeRecording())

        let blkIn = DispatchSemaphore(value: 0), blkOut = DispatchSemaphore(value: 0)
        adm.admQueue.async { blkIn.signal(); _ = blkOut.wait(timeout: .now() + .seconds(15)) }
        XCTAssertEqual(blkIn.wait(timeout: .now() + .seconds(15)), .success)
        defer { blkOut.signal() }

        XCTAssertTrue(cap.startRecording())
        XCTAssertEqual(unavail.wait(timeout: .now() + .seconds(15)), .success)
        XCTAssertTrue(waitForCondition { fanOut.attachedConsumerCount == 0 })
        // Barrier on worker: guarantees worker finished releaseOnUtilityQueue BEFORE our late retireAndDetach!
        if let probe = fanOut.makeAdapter() { probe.detach() }

        weak var weakObj: TrackedFactory?
        autoreleasepool {
            let obj = TrackedFactory()
            weakObj = obj
            _ = cap.retireAndDetach(retainUntilReleased: obj)
        }
        // Keep `cap` alive on purpose: without C2's `resourcesReleased` flag, `cap.handle` would retain `obj`!
        XCTAssertTrue(waitForCondition { weakObj == nil }, "C2: object retained after ADM release must not leak while adapter lives")
        withExtendedLifetime(cap) {}
    }

    // MARK: - Simplification 6.4: PhysicalBindingRegistry reclaims unused entries safely

    func testSimplification64PhysicalBindingRegistryReclaimsEntriesAndPreventsCollision() {
        final class DummyDevice: @unchecked Sendable {}
        let beforeCount = PhysicalBindingRegistry.shared.entryCountForTesting
        let dev = DummyDevice()
        var detachCalls = 0
        let g1 = PhysicalBindingRegistry.shared.install(on: dev) {}
        XCTAssertEqual(PhysicalBindingRegistry.shared.entryCountForTesting, beforeCount + 1)
        PhysicalBindingRegistry.shared.detachIfCurrent(on: dev, generation: g1) { detachCalls += 1 }
        XCTAssertEqual(detachCalls, 1)
        XCTAssertEqual(PhysicalBindingRegistry.shared.entryCountForTesting, beforeCount, "6.4: registry must reclaim entry after final detach")

        // Reinstall after reclamation gets a strictly higher global generation so stale g1 detach is ignored!
        let g2 = PhysicalBindingRegistry.shared.install(on: dev) {}
        XCTAssertGreaterThan(g2, g1)
        PhysicalBindingRegistry.shared.detachIfCurrent(on: dev, generation: g1) { detachCalls += 1 }
        XCTAssertEqual(detachCalls, 1, "6.4: stale generation must never detach reinstalled binding after entry reclamation")
        PhysicalBindingRegistry.shared.detachIfCurrent(on: dev, generation: g2) { detachCalls += 1 }
        XCTAssertEqual(detachCalls, 2)
        XCTAssertEqual(PhysicalBindingRegistry.shared.entryCountForTesting, beforeCount)
    }
}
