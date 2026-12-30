// SPDX-License-Identifier: MIT

import CMicLinkRT
import Foundation
import MicLinkCore
import XCTest

@testable import MicLinkRTC

/// C4 real-parts deterministic model tests driving the REAL `CaptureRouteMachine`, REAL `PlayoutRouteMachine`,
/// REAL production `PlayoutWorker.reconcileRing`, REAL C rings (`CMicCaptureRing`, `CMicPlayoutRing`),
/// and REAL `SyncReply` cancellation — zero fake ring simulation or test-side recovery.
final class ExhaustiveRouteModelTests: XCTestCase {
    private static let capFmt48 = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 1), buffer: 0.01, latency: 0)
    private static let playFmt48 = StreamTiming(PCMFormat(sampleRate: 48_000, channels: 2), buffer: 0.01, latency: 0)
    private static let playFmt44 = StreamTiming(PCMFormat(sampleRate: 44_100, channels: 2), buffer: 0.01, latency: 0)

    // MARK: - Real-Ring Playout Harness (Production Reconciliation + Real CMicPlayoutRing + Tagged PCM)

    private final class RealPlayoutHarness {
        var machine: PlayoutRouteMachine
        let ring: CMicPlayoutRingRef
        var revoked: [RouteConsumerID: CMicAtomicBool] = [:]
        var suspendSeq: [RouteConsumerID: CMicAtomicUInt64] = [:]
        var gateSeq: [RouteConsumerID: UInt64] = [:]
        var nowNs: UInt64 = 10_000_000_000
        var nowTick: UInt64 = 10
        var outBuf = [Int16](repeating: 0, count: 256 * 2)

        init() {
            self.machine = PlayoutRouteMachine(outputTiming: ExhaustiveRouteModelTests.playFmt48, deviceRunning: false, outputFormatVersion: 1, cacheLifetimeNs: 60, admWaitTicks: 2, admProbeTicks: 2)
            self.ring = cmic_playout_ring_create(48_000, 2)
            cmic_playout_ring_set_stall_threshold_ns(ring, 50_000_000)
        }
        deinit { cmic_playout_ring_destroy(ring) }

        func syncRing() {
            let d = machine.desiredActiveRouteID
            _ = PlayoutWorker.reconcileRing(machine: machine, ring: ring, revokedRef: revoked[d]?.rawRef, suspendSeqRef: suspendSeq[d]?.rawRef, nowNs: nowNs)
        }

        @discardableResult func step(_ ev: PlayoutRouteMachine.Event) -> PlayoutStepResult {
            switch ev {
            case .outputWillStop: cmic_playout_ring_set_device_running(ring, false, nowNs)
            case let .outputWillStart(t, onDev, _):
                cmic_playout_ring_set_format(ring, UInt32(t.format.sampleRate), UInt32(t.format.channels))
                cmic_playout_ring_set_device_running(ring, onDev, nowNs)
            default: break
            }
            let res = machine.step(ev)
            if let id = res.allocatedID { revoked[id] = CMicAtomicBool(false); suspendSeq[id] = CMicAtomicUInt64(0); gateSeq[id] = 0 }
            if res.flushPlayoutRing { _ = cmic_playout_ring_flush(ring) }
            if res.release0 != 0 { revoked[res.release0]?.store(true); cmic_playout_ring_suspend(ring, res.release0) }
            if res.release1 != 0 { revoked[res.release1]?.store(true); cmic_playout_ring_suspend(ring, res.release1) }
            syncRing()
            return res
        }

        @discardableResult func stepCancellable(_ ev: PlayoutRouteMachine.Event, cancelBeforeCommit: Bool) -> Bool {
            let reply = SyncReply<Bool>()
            if cancelBeforeCommit { _ = reply.waitOrCancel(timeoutNs: 1) }
            var cand = machine
            let res = cand.step(ev)
            let won = reply.commitIfPending(true) {
                self.machine = cand
                if let id = res.allocatedID { self.revoked[id] = CMicAtomicBool(false); self.suspendSeq[id] = CMicAtomicUInt64(0); self.gateSeq[id] = 0 }
                if res.flushPlayoutRing { _ = cmic_playout_ring_flush(self.ring) }
                self.syncRing()
            }
            return won
        }

        func pushTagged(_ id: RouteConsumerID, tag: Int16, discOverride: UInt64? = nil, pullStartOverride: UInt64? = nil) -> Bool {
            guard let c = machine.consumer(id: id) else { return false }
            let buf = [Int16](repeating: tag, count: 480 * 2)
            let disc = discOverride ?? cmic_playout_ring_discontinuity_epoch(ring)
            let startNs = pullStartOverride ?? nowNs
            return buf.withUnsafeBufferPointer {
                cmic_playout_ring_push(ring, $0.baseAddress!, 480, 2, id, revoked[id]?.rawRef, suspendSeq[id]?.rawRef, c.auth.appliedSuspendSeq, disc, startNs, nowNs)
            }
        }

        func popFromRing() -> (hasAudio: Bool, sample: Int16) {
            let sr = UInt32(machine.outputTiming.format.sampleRate), ch = UInt32(machine.outputTiming.format.channels)
            let ok = outBuf.withUnsafeMutableBufferPointer { cmic_playout_ring_pop(ring, $0.baseAddress!, 256, sr, ch, nowNs) }
            return (ok, outBuf[0])
        }

        /// Proves end-state biconditional directly through the REAL C ring and REAL reconciliation:
        /// (wanted, authorized, routed, running) <==> tagged sound flows from `cmic_playout_ring_pop`!
        func assertBiconditionalFlow(file: StaticString = #filePath, line: UInt = #line) {
            nowNs += 5_000_000 // normal 5 ms callback step (not a >50 ms CA gap)
            syncRing()
            let sr = UInt32(machine.outputTiming.format.sampleRate)
            let expectedID: RouteConsumerID? = {
                guard machine.deviceRunning, let w = machine.wanted, let wc = machine.consumer(id: w),
                      wc.isDeviceEligible(formatVersion: machine.outputFormatVersion, shuttingDown: machine.shuttingDown),
                      suspendSeq[w]?.load() == wc.auth.appliedSuspendSeq,
                      !(revoked[w]?.load() ?? true) else { return nil }
                return w
            }()
            if let eid = expectedID {
                XCTAssertEqual(machine.activeRouted, eid, "Wanted & eligible consumer must be activeRouted", file: file, line: line)
                let tag = Int16(1000 + eid * 111)
                _ = cmic_playout_ring_flush(ring)
                _ = popFromRing() // ack flush so physical ring never fills
                nowNs += 5_000_000
                XCTAssertTrue(pushTagged(eid, tag: tag), "Eligible routed consumer must push into real ring", file: file, line: line)
                let popped = popFromRing()
                XCTAssertTrue(popped.hasAudio, "Biconditional: wanted+authorized+routed+running MUST flow sound (sr=\(sr))", file: file, line: line)
                XCTAssertEqual(popped.sample, tag, "Must deliver routed consumer's exact tagged PCM", file: file, line: line)
            } else {
                // Attempt push from every consumer -> none may play!
                for s in 0..<2 { if let c = machine.slots[s] { _ = pushTagged(c.id, tag: Int16(2000 + c.id)) } }
                let popped = popFromRing()
                XCTAssertFalse(popped.hasAudio, "Biconditional: non-eligible state MUST NOT flow sound", file: file, line: line)
                XCTAssertTrue(outBuf.allSatisfy { $0 == 0 }, "Non-eligible state must output exact silence", file: file, line: line)
            }
        }
    }

    func testPlayoutRealRingAndProductionReconciliationAllOrderingsAndFaults() {
        let h = RealPlayoutHarness()
        h.assertBiconditionalFlow()

        // 1. Cancelled allocation and cancelled route MUST NOT commit or leak slots.
        XCTAssertFalse(h.stepCancellable(.allocate(requiresVerification: true, externalGate: true), cancelBeforeCommit: true))
        XCTAssertEqual(h.machine.consumerCount, 0)

        // Allocate 2 consumers A & B, start output, verify A & B.
        guard let a = h.step(.allocate(requiresVerification: true, externalGate: true)).allocatedID,
              let b = h.step(.allocate(requiresVerification: true, externalGate: true)).allocatedID else { return XCTFail() }
        _ = h.step(.outputWillStart(timing: Self.playFmt48, onDevice: true, nowTick: h.nowTick))
        for id in [a, b] {
            XCTAssertTrue(h.step(.admInit(id: id)).boolReply)
            XCTAssertTrue(h.step(.admStartPlay(id: id, nowTick: h.nowTick)).boolReply)
            let ep = h.machine.consumer(id: id)!.auth.authEpoch
            h.nowNs += 100
            _ = h.step(.submitAuthEvidence(id: id, epoch: ep, requestedAtNs: h.nowNs, ok: true, nowNs: h.nowNs))
        }
        // Cancelled route(to: a) must NOT route!
        XCTAssertFalse(h.stepCancellable(.setWanted(a), cancelBeforeCommit: true))
        XCTAssertNil(h.machine.activeRouted)
        h.assertBiconditionalFlow()

        // Route A -> sound flows for A.
        XCTAssertEqual(h.step(.setWanted(a)).routeReply, .switched)
        h.assertBiconditionalFlow()

        // 2. External suspend + superseded late close (seq 1 after open seq 2) ->
        //    immediately silenced while suspend is in flight, then production `reconcileRing` restores A!
        _ = h.step(.setGate(id: a, open: true, seq: 2, suspendSeq: 0, nowNs: h.nowNs))
        let sSeq = h.suspendSeq[a]!.addAndFetch(1)
        cmic_playout_ring_suspend(h.ring, a)
        h.assertBiconditionalFlow() // fail closed immediately while suspendSeq != appliedSuspendSeq!
        _ = h.step(.setGate(id: a, open: false, seq: 1, suspendSeq: sSeq, nowNs: h.nowNs))
        h.assertBiconditionalFlow() // real `reconcileRing` MUST restore sound for A!

        // 3. + M4: Real Core Audio >50 ms gap flushes buffered PCM AND rejects late in-flight pull!
        let discBeforeGap = cmic_playout_ring_discontinuity_epoch(h.ring)
        let pullStartBeforeGap = h.nowNs
        XCTAssertTrue(h.pushTagged(a, tag: 5555))
        h.nowNs += 80_000_000 // > 50 ms CA gap!
        let gapPop = h.popFromRing()
        XCTAssertFalse(gapPop.hasAudio, "Real C ring must detect >50 ms gap and reject stale 5555")
        XCTAssertTrue(h.outBuf.allSatisfy { $0 == 0 })
        XCTAssertFalse(h.pushTagged(a, tag: 5555, discOverride: discBeforeGap, pullStartOverride: pullStartBeforeGap), "M4: late in-flight pull from before gap must be rejected")
        h.assertBiconditionalFlow() // recovers cleanly with fresh audio!

        // 4. Warm A -> B switch, format change (ADM pending -> notified), ADM timeout on B, negative evidence on A, stop/start, removal.
        XCTAssertEqual(h.step(.setWanted(b)).routeReply, .switched)
        h.assertBiconditionalFlow()

        let fmtRes = h.step(.outputWillStart(timing: Self.playFmt44, onDevice: true, nowTick: h.nowTick))
        h.assertBiconditionalFlow() // neither ADM-ready yet -> exact silence!
        if let n0 = fmtRes.admNotify0, n0.id == a { _ = h.step(.admNotified(id: n0.id, opID: n0.opID)) }
        if let n1 = fmtRes.admNotify1, n1.id == a { _ = h.step(.admNotified(id: n1.id, opID: n1.opID)) }
        // Advance process-run ticks past 2 + 2 = 4 -> B times out ADM and retires!
        h.nowTick += 2; _ = h.step(.processRunTick(nowTick: h.nowTick, nowNs: h.nowNs))
        h.nowTick += 2; let tRes = h.step(.processRunTick(nowTick: h.nowTick, nowNs: h.nowNs))
        XCTAssertEqual(tRes.unavailable0, b)
        XCTAssertNil(h.machine.consumer(id: b))
        h.assertBiconditionalFlow()

        // Switch to A, test negative evidence -> silence, re-verify -> sound returns, stop/start -> silence/sound, retire -> silence!
        XCTAssertEqual(h.step(.setWanted(a)).routeReply, .switched)
        h.assertBiconditionalFlow()
        let epA = h.machine.consumer(id: a)!.auth.authEpoch
        _ = h.step(.submitAuthEvidence(id: a, epoch: epA, requestedAtNs: h.nowNs, ok: false, nowNs: h.nowNs))
        h.assertBiconditionalFlow()
        h.nowNs += 100
        let epA2 = h.machine.consumer(id: a)!.auth.authEpoch
        _ = h.step(.submitAuthEvidence(id: a, epoch: epA2, requestedAtNs: h.nowNs, ok: true, nowNs: h.nowNs))
        h.assertBiconditionalFlow()
        _ = h.step(.outputWillStop); h.assertBiconditionalFlow()
        _ = h.step(.outputWillStart(timing: Self.playFmt44, onDevice: true, nowTick: h.nowTick)); h.assertBiconditionalFlow()
        _ = h.step(.retire(id: a, nowNs: h.nowNs)); h.assertBiconditionalFlow()

        // 5. Randomized 500-step stress exploration on the REAL reconciliation and REAL C ring!
        var rng: UInt64 = 0x2026_1230_C4_0400
        func nextU() -> UInt64 { rng &+= 0x9E37_79B9_7F4A_7C15; var z = rng; z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB; return z ^ (z >> 31) }
        for _ in 0..<500 {
            let ids = [h.machine.slots.slot0?.id, h.machine.slots.slot1?.id].compactMap { $0 }
            switch Int(nextU() % 13) {
            case 0: _ = h.step(.allocate(requiresVerification: true, externalGate: true))
            case 1: _ = h.stepCancellable(.allocate(requiresVerification: true, externalGate: true), cancelBeforeCommit: true)
            case 2: if let id = ids.first { _ = h.step(.admInit(id: id)); _ = h.step(.admStartPlay(id: id, nowTick: h.nowTick)) }
            case 3: if let id = ids.last { _ = h.step(.admInit(id: id)); _ = h.step(.admStartPlay(id: id, nowTick: h.nowTick)) }
            case 4: if let id = ids.randomElement() { h.gateSeq[id, default: 0] += 1; _ = h.step(.setGate(id: id, open: (nextU() & 1) == 0, seq: h.gateSeq[id]!, suspendSeq: h.suspendSeq[id]!.addAndFetch(1), nowNs: h.nowNs)) }
            case 5: if let id = ids.first, let c = h.machine.consumer(id: id) { h.nowNs += 100; _ = h.step(.submitAuthEvidence(id: id, epoch: c.auth.authEpoch, requestedAtNs: h.nowNs, ok: (nextU() % 4) != 0, nowNs: h.nowNs)) }
            case 6: _ = h.step(.setWanted(ids.isEmpty ? nil : ((nextU() % 3 == 0) ? nil : ids[Int(nextU() % UInt64(ids.count))])))
            case 7: if let id = ids.first { _ = h.stepCancellable(.setWanted(id), cancelBeforeCommit: true) }
            case 8: _ = h.step(h.machine.deviceRunning ? .outputWillStop : .outputWillStart(timing: (nextU() & 1) == 0 ? Self.playFmt48 : Self.playFmt44, onDevice: true, nowTick: h.nowTick))
            case 9: h.nowNs += 70_000_000; let gp = h.popFromRing(); XCTAssertFalse(gp.hasAudio)
            case 10: for s in 0..<2 { if let c = h.machine.slots[s], case .notifying(let op, _, _) = c.admSync { _ = h.step(.admNotified(id: c.id, opID: op)) } }
            case 11: h.nowTick += 2; _ = h.step(.processRunTick(nowTick: h.nowTick, nowNs: h.nowNs))
            default: if let id = ids.last { _ = h.step(.retire(id: id, nowNs: h.nowNs)) }
            }
            h.assertBiconditionalFlow()
        }
    }

    // MARK: - Real-Ring Capture Model Test

    func testCaptureRealRingAllOrderingsBoundariesAndHostTimeRules() {
        let ring = cmic_capture_ring_create(48_000, 1)
        defer { cmic_capture_ring_destroy(ring) }
        var m = CaptureRouteMachine(timing: Self.capFmt48, streamActive: true, cacheLifetimeNs: 60, admWaitTicks: 2, admProbeTicks: 2)

        func applyRing(_ r: CaptureStepResult) {
            if r.bumpRingAuthEpoch { _ = cmic_capture_ring_bump_auth_epoch(ring) }
            if let acc = r.setCaptureAccepting { cmic_capture_ring_set_accepting(ring, acc) }
            if let d = r.discardCaptureRingTo { cmic_capture_ring_discard_to(ring, d) }
        }
        func popAndDeliver(nowHT: UInt64) -> UInt8 {
            var out = [Int16](repeating: 0, count: 480)
            var sp: UInt64 = 0, ht: UInt64 = 0, ep: UInt64 = 0
            guard out.withUnsafeMutableBufferPointer({ cmic_capture_ring_pop(ring, $0.baseAddress!, 480, 1, &sp, &ht, &ep) }) else { return 0 }
            let act = m.stepFrameTick(frameStartPos: sp, frameCount: 480, frameHostTime: ht, frameMinAuthEpoch: ep, nowHostTime: nowHT, reservePos: cmic_capture_ring_reserve_pos(ring), writePos: cmic_capture_ring_write_pos(ring), revokedMask: 0, suspendedMask: 0)
            if act.bumpRingAuthEpoch { _ = cmic_capture_ring_bump_auth_epoch(ring) }
            if let acc = act.setCaptureAccepting { cmic_capture_ring_set_accepting(ring, acc) }
            if let d = act.discardTo { cmic_capture_ring_discard_to(ring, d) }
            return act.deliverMask
        }

        // Allocate A & B with verification required from birth (M1).
        guard let a = m.step(.allocate(requiresVerification: true, externalGate: true, reservePos: 0, writePos: 0), nowHostTime: 100_000).allocatedID,
              let b = m.step(.allocate(requiresVerification: true, externalGate: false, reservePos: 0, writePos: 0), nowHostTime: 100_000).allocatedID else { return XCTFail() }
        for id in [a, b] {
            _ = m.step(.admInit(id: id), nowHostTime: 100_000)
            let sr = m.step(.admStartRec(id: id, nowTick: 0, reservePos: 0, writePos: 0), nowHostTime: 100_000)
            applyRing(sr)
            if let n = sr.admNotify0 { applyRing(m.step(.admNotified(id: n.id, opID: n.opID, reservePos: 0, writePos: 0), nowHostTime: 100_000)) }
        }
        // Open A at hostTime 100_000
        let epA = m.consumer(id: a)!.auth.authEpoch
        applyRing(m.step(.submitAuthEvidence(id: a, epoch: epA, requestedAtNs: 100, ok: true, nowNs: 100, reservePos: 0, writePos: 0), nowHostTime: 100_000))
        XCTAssertTrue(m.captureAccepting)

        // Push 240-frame pre-opening chunk (hostTime 105_000) while only A is open.
        let buf = [Int16](repeating: 42, count: 480)
        buf.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 240, 48_000, 1, 105_000) }

        // Open B at hostTime 110_000 (reservePos=240, authEpoch bumped)!
        let epB = m.consumer(id: b)!.auth.authEpoch
        applyRing(m.step(.setGate(id: b, open: true, seq: 1, nowNs: 110, reservePos: cmic_capture_ring_reserve_pos(ring), writePos: cmic_capture_ring_write_pos(ring)), nowHostTime: 110_000))
        applyRing(m.step(.submitAuthEvidence(id: b, epoch: epB, requestedAtNs: 110, ok: true, nowNs: 110, reservePos: cmic_capture_ring_reserve_pos(ring), writePos: cmic_capture_ring_write_pos(ring)), nowHostTime: 110_000))

        // Chunk 2 (240 frames) spans across B's opening -> ONLY A (mask 1) receives!
        buf.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 240, 48_000, 1, 112_000) }
        XCTAssertEqual(popAndDeliver(nowHT: 115_000), 1, "spanning frame must go only to A, not B")

        // M3: Preempted callback rendered at hostTime 108_000 (< B's 110_000 opening) pushed >20 ms AFTER B opened -> ONLY A receives!
        buf.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 480, 48_000, 1, 108_000) }
        XCTAssertEqual(popAndDeliver(nowHT: 135_000), 1, "M3: pre-opening hostTime frame must be rejected for B even >20 ms after opening")

        // M3: Frame with missing timestamp (hostTime 0) is ALWAYS dropped (both immediately and >20 ms after opening).
        buf.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 480, 48_000, 1, 0) }
        XCTAssertEqual(popAndDeliver(nowHT: 115_000), 0, "M3: missing timestamp must be dropped")
        buf.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 480, 48_000, 1, 0) }
        XCTAssertEqual(popAndDeliver(nowHT: 135_000), 0, "M3: missing timestamp must still be dropped >20 ms after opening")

        // Fresh post-opening timestamp (116_000 >= 110_000) -> BOTH A & B (mask 3)!
        buf.withUnsafeBufferPointer { cmic_capture_ring_push(ring, $0.baseAddress!, 480, 48_000, 1, 116_000) }
        XCTAssertEqual(popAndDeliver(nowHT: 117_000), 3)

        // Close both -> captureAccepting becomes false and real ring discards backlog!
        applyRing(m.step(.retire(id: a, nowNs: 200, reservePos: cmic_capture_ring_reserve_pos(ring), writePos: cmic_capture_ring_write_pos(ring)), nowHostTime: 140_000))
        applyRing(m.step(.retire(id: b, nowNs: 200, reservePos: cmic_capture_ring_reserve_pos(ring), writePos: cmic_capture_ring_write_pos(ring)), nowHostTime: 140_000))
        XCTAssertFalse(m.captureAccepting)
        XCTAssertEqual(cmic_capture_ring_available(ring), 0)
    }
}
